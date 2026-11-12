import DigiaMediaCache
import Foundation
import Testing

@testable import DigiaVideoEngine

// The engine's video warm against a range cache on a fake origin. Playing the warmed bytes back
// needs a mounted `MediaVideo`, so that test stays in the core.

/// Serves one body per URL, sliced by the asked range; a URL it doesn't know fails.
private actor FakeOrigin: RangeFetchClient {
    private var bodies: [String: Data] = [:]
    private(set) var calls = 0

    func set(_ body: Data, for url: URL) { bodies[url.absoluteString] = body }

    func fetch(url: URL, range: Range<Int64>?) async throws -> RangeFetchResponse {
        calls += 1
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

    @Test("warming an item already cached makes no request")
    func warmingCachedItemMakesNoRequest() async {
        await origin.set(Data(repeating: 7, count: 256 * 1_024), for: video)
        let store = store()

        await warmVideoBytes(video.absoluteString, bytes: Self.warmBytes, store: store)
        await warmVideoBytes(video.absoluteString, bytes: Self.warmBytes, store: store)

        #expect(await origin.calls == 1)
    }

    // Guards `catch { return 0 }` in `warmVideoBytes`: a failed warm answers 0, so the throughput
    // sample the story plan takes from it is never a fast one (V8-01).
    @Test("a warm the origin refuses answers 0 bytes")
    func failedWarmAnswersZero() async {
        let delivered = await warmVideoBytes(video.absoluteString, bytes: Self.warmBytes, store: store())

        #expect(delivered == 0)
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
