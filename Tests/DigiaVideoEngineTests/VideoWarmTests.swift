import Foundation
import Testing

@testable import DigiaVideoEngine

// The engine's video warm against a range cache on a fake origin. Playing the warmed bytes back
// needs a mounted `MediaVideo`, so that test stays in the core.

/// Serves one body per URL, sliced by the asked range; a URL it doesn't know fails.
private actor FakeOrigin: RangeFetchClient {
    private var bodies: [String: Data] = [:]
    private var fetches = 0

    func set(_ body: Data, for url: URL) { bodies[url.absoluteString] = body }

    /// How many times the cache went to the origin.
    func fetchCount() -> Int { fetches }

    func fetch(url: URL, range: Range<Int64>?) async throws -> RangeFetchResponse {
        fetches += 1
        guard let body = bodies[url.absoluteString] else { throw URLError(.badServerResponse) }
        let lower = min(Int(range?.lowerBound ?? 0), body.count)
        let upper = range.map { $0.upperBound == .max ? body.count : min(Int($0.upperBound), body.count) } ?? body.count
        let slice = lower < upper ? body.subdata(in: lower ..< upper) : Data()
        return RangeFetchResponse(
            contentType: "video/mp4", totalLength: Int64(body.count), rangeSupported: true,
            chunks: AsyncThrowingStream { continuation in
                if !slice.isEmpty { continuation.yield(slice) }
                continuation.finish()
            })
    }
}

extension EngineTests {
    @Suite("Video warm", .tags(.media, .unit))
    struct VideoWarmTests {
        private static let warmBytes = 64 * 1_024
        private let origin = FakeOrigin()
        private let video = URL(string: "https://warm.test/clip.mp4")!

        private func store() -> MediaRangeCacheStore {
            MediaRangeCacheStore(
                folder: FileManager.default.temporaryDirectory
                    .appendingPathComponent("digia-video-engine-test-\(UUID().uuidString)", isDirectory: true),
                client: origin)
        }

        // Guards `catch { return 0 }` in `warmVideoBytes`: a failed warm answers 0, so the throughput
        // sample the story plan takes from it is never a fast one (V8-01).
        @Test("a warm the origin refuses answers 0 bytes")
        func failedWarmAnswersZero() async {
            let delivered = await warmVideoBytes(video.absoluteString, bytes: Self.warmBytes, store: store())

            #expect(delivered == 0)
        }

        // WARM-01
        // Guards the stored-bytes check in `MediaRangeCacheStore.serve` (`planCacheActions`) as `warmVideoBytes`
        // reaches it: a warm of bytes already stored makes no call to the origin.
        @Test("warming a range that is already stored makes no upstream call")
        func warmingStoredBytesMakesNoUpstreamCall() async {
            await origin.set(Data(repeating: 7, count: 200_000), for: video)
            let store = store()
            let first = await warmVideoBytes(video.absoluteString, bytes: Self.warmBytes, store: store)
            let calls = await origin.fetchCount()
            #expect(first == Self.warmBytes)
            #expect(calls > 0, "the first warm fetched")

            let second = await warmVideoBytes(video.absoluteString, bytes: Self.warmBytes, store: store)

            #expect(second == Self.warmBytes)
            #expect(await origin.fetchCount() == calls, "the second warm went upstream again")
        }

        // WARM-03
        // Guards `guard MediaResourceLoader.isCacheable(parsed)` in `warmVideoBytes`: a stream (HLS) has nothing
        // to warm, so the warm fetches and stores nothing and answers 0 even though the origin would serve it.
        @Test("a warm of a stream fetches nothing and answers 0")
        func warmingAStreamFetchesNothing() async {
            let stream = URL(string: "https://warm.test/live/master.m3u8?token=abc")!
            await origin.set(Data(repeating: 1, count: 512), for: stream)

            let delivered = await warmVideoBytes(stream.absoluteString, bytes: 512, store: store())

            #expect(delivered == 0)
            #expect(await origin.fetchCount() == 0)
        }

        // Guards `min(asked, Int(total))` in `warmVideoBytes`: a clip shorter than the window delivers
        // all of it, not the window, so a short clip does not overstate throughput (V8-01).
        @Test("a clip shorter than the window answers its own length")
        func shortClipAnswersItsLength() async {
            let clip = Data(repeating: 7, count: 10_000)
            await origin.set(clip, for: video)

            let delivered = await warmVideoBytes(video.absoluteString, bytes: clip.count + 4_096, store: store())

            #expect(delivered == clip.count)
        }
    }
}
