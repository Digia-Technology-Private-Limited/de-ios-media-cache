import AVFoundation
import Foundation
import Testing
@testable import DigiaVideoEngine

// MARK: - Fakes

/// Fake fetch layer: serves canned bodies per URL, records every call, and can
/// delay responses to force reader overlap or observe cancellation.
internal final actor FakeRangeFetchClient: RangeFetchClient {
    internal struct Behavior: Sendable {
        var body: Data
        var contentType: String?
        var totalLength: Int64?
        var rangeSupported: Bool
    }

    private var behaviors: [String: Behavior] = [:]
    private var calls: [(url: URL, range: Range<Int64>?)] = []
    private var delayNanoseconds: UInt64 = 0
    private var chunkSize = 0
    private var chunkDelayNanoseconds: UInt64 = 0
    private var failAllCalls = false
    private var observedCancellation = false
    private var breakNextAfter: Int?

    internal func setBehavior(url: URL, body: Data, contentType: String? = "video/mp4", totalLength: Int64? = nil, rangeSupported: Bool = true) {
        behaviors[url.absoluteString] = Behavior(
            body: body,
            contentType: contentType,
            totalLength: totalLength,
            rangeSupported: rangeSupported
        )
    }

    internal func setDelay(_ nanoseconds: UInt64) {
        delayNanoseconds = nanoseconds
    }

    /// Streams range bodies in `size`-byte chunks, one every `delayNanoseconds`, as a
    /// network does, so a reader can be cancelled while a fetch is part way.
    internal func setChunking(size: Int, delayNanoseconds: UInt64) {
        chunkSize = size
        chunkDelayNanoseconds = delayNanoseconds
    }

    /// The next fetch delivers `bytes` of its body, then the connection drops.
    internal func breakNextFetch(after bytes: Int) {
        breakNextAfter = bytes
    }

    internal func enableFailAllCalls() {
        failAllCalls = true
    }

    internal func callCount() -> Int {
        calls.count
    }

    internal func recordedRanges() -> [Range<Int64>?] {
        calls.map(\.range)
    }

    private func noteCancellation() {
        observedCancellation = true
    }

    internal func didObserveCancellation() -> Bool {
        observedCancellation
    }

    internal func fetch(url: URL, range: Range<Int64>?) async throws -> RangeFetchResponse {
        calls.append((url, range))
        if failAllCalls {
            throw URLError(.cannotLoadFromNetwork)
        }
        if delayNanoseconds > 0 {
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                observedCancellation = true
                throw error
            }
        }
        try Task.checkCancellation()
        guard let behavior = behaviors[url.absoluteString] else {
            throw URLError(.fileDoesNotExist)
        }
        let total = behavior.totalLength ?? Int64(behavior.body.count)
        let slice: Data
        if !behavior.rangeSupported {
            slice = behavior.body
        } else if let range {
            let lower = min(Int(range.lowerBound), behavior.body.count)
            let upper = range.upperBound == Int64.max ? behavior.body.count : min(Int(range.upperBound), behavior.body.count)
            slice = lower < upper ? behavior.body.subdata(in: lower ..< upper) : Data()
        } else {
            slice = behavior.body
        }
        if let cut = breakNextAfter {
            breakNextAfter = nil
            let delivered = slice.prefix(cut)
            return RangeFetchResponse(
                contentType: behavior.contentType,
                totalLength: total,
                rangeSupported: behavior.rangeSupported,
                chunks: AsyncThrowingStream { continuation in
                    continuation.yield(Data(delivered))
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                }
            )
        }
        let size = chunkSize
        let pause = chunkDelayNanoseconds
        return RangeFetchResponse(
            contentType: behavior.contentType,
            totalLength: total,
            rangeSupported: behavior.rangeSupported,
            chunks: AsyncThrowingStream { continuation in
                guard size > 0 else {
                    if !slice.isEmpty {
                        continuation.yield(slice)
                    }
                    continuation.finish()
                    return
                }
                let producer = Task {
                    var start = 0
                    while start < slice.count {
                        do {
                            try await Task.sleep(nanoseconds: pause)
                        } catch {
                            Task { await self.noteCancellation() }
                            continuation.finish(throwing: error)
                            return
                        }
                        let end = min(start + size, slice.count)
                        continuation.yield(slice.subdata(in: start ..< end))
                        start = end
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in producer.cancel() }
            }
        )
    }
}

// MARK: - Helpers

private func testFolder() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("digia-media-cache-test-\(UUID().uuidString)", isDirectory: true)
}

private func patternBody(count: Int) -> Data {
    Data((0 ..< count).map { UInt8($0 % 251) })
}

/// Counts and concatenates the chunks one `serve` call delivers via `onData`.
/// A class (not an actor) because `onData` is synchronous; `Sendable` by lock.
private final class ChunkTally: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks = 0
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        chunks += 1
        data.append(chunk)
    }

    var bytes: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }

    var chunkCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return chunks
    }
}

private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while await !condition() {
        if Date() > deadline {
            return false
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return true
}

// MARK: - Contract suite

@Suite("Media range cache contract", .tags(.media, .unit))
struct MediaRangeCacheStoreTests {
    private func makeStore(fake: FakeRangeFetchClient, maxBytes: Int64 = 256 * 1_024 * 1_024) -> (MediaRangeCacheStore, URL) {
        let folder = testFolder()
        return (MediaRangeCacheStore(folder: folder, maxBytes: maxBytes, client: fake), folder)
    }

    private func videoURL(_ name: String = "video.mp4") -> URL {
        URL(string: "https://cdn.example.com/\(name)")!
    }

    @Test("range read stores bytes and serves them")
    func rangeReadStoresBytes() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 256)
        await fake.setBehavior(url: url, body: body)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        let data = try await store.read(url: url, offset: 10, length: 10)

        #expect(data == body.subdata(in: 10 ..< 20))
        #expect(await fake.callCount() == 1)
        #expect(await fake.recordedRanges().first == (10 ..< 20))
    }

    // Fails if a fetch that broke off leaves anything that stops the next warm asking the
    // network: the `fetches[fetch.id] = nil` in `finish`, or a stored length/range past what was written.
    @Test("a warm that broke off fetches only the rest on the next warm")
    func brokenOffWarmResumesOnTheNextWarm() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 8_192)
        await fake.setBehavior(url: url, body: body)
        await fake.breakNextFetch(after: 3_000)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: URLError.self) { try await store.warm(url: url, offset: 0, length: 8_192) }
        try await store.warm(url: url, offset: 0, length: 8_192)

        #expect(await fake.recordedRanges() == [0 ..< 8_192, 3_000 ..< 8_192])
        #expect(try await store.read(url: url, offset: 0, length: 8_192) == body)
        #expect(await fake.callCount() == 2)
    }

    @Test("repeat read of the same range performs zero fetches")
    func repeatReadPerformsZeroFetches() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 256)
        await fake.setBehavior(url: url, body: body)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = try await store.read(url: url, offset: 0, length: 64)
        let second = try await store.read(url: url, offset: 0, length: 64)

        #expect(first == second)
        #expect(await fake.callCount() == 1)
    }

    // Guards the pass-through degrade in `runFetch`: a disk write failure must not
    // fail playback. A directory sits at the entry's file path (mirroring the
    // private `fileName(for:key:)` — "`<key>.mp4`" here), so opening it for
    // updating throws, like a write to a full or purged disk. The fetched bytes
    // are still delivered, and the entry stays unwritable: later reads keep
    // fetching instead of serving stored bytes.
    @Test("a disk write failure still plays the fetched bytes and stops persisting")
    func diskWriteFailureDegradesToPassThrough() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 256)
        await fake.setBehavior(url: url, body: body)
        let folder = testFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let blocker = folder.appendingPathComponent("\(mediaCacheKey(for: url)).mp4", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        let store = MediaRangeCacheStore(folder: folder, client: fake)

        let first = try await store.read(url: url, offset: 0, length: 64)

        #expect(first == body.subdata(in: 0 ..< 64))
        #expect(await fake.callCount() == 1)

        try FileManager.default.removeItem(at: blocker)
        _ = try await store.read(url: url, offset: 0, length: 64)
        _ = try await store.read(url: url, offset: 0, length: 64)
        #expect(await fake.callCount() == 3)
    }

    // Guards the idle-handle close in `release(_:)`: while a fetch is using an
    // entry its handle is open, but once no serve or fetch is using it the handle
    // is dropped (reopened lazily), so many small entries can't pile up FDs
    // toward iOS's 256 soft limit.
    @Test("idle entries hold no open file handle")
    func idleEntriesHoldNoOpenHandle() async throws {
        let fake = FakeRangeFetchClient()
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = (0 ..< 10).map { videoURL("clip-\($0).mp4") }
        for url in urls {
            await fake.setBehavior(url: url, body: patternBody(count: 1_024))
        }
        // Stream the first read in small delayed chunks so its fetch — and its
        // open handle — stays alive long enough to observe.
        await fake.setChunking(size: 100, delayNanoseconds: 200_000_000)

        let first = urls[0]
        let read = Task { try await store.read(url: first, offset: 0, length: nil) }
        #expect(await waitUntil { await store.isHandleOpen(for: first) }, "handle opens while the entry is in use")
        #expect(try await read.value == patternBody(count: 1_024))
        #expect(await store.isHandleOpen(for: first) == false)

        await fake.setChunking(size: 0, delayNanoseconds: 0)
        for url in urls.dropFirst() {
            _ = try await store.read(url: url, offset: 0, length: 64)
            #expect(await store.isHandleOpen(for: url) == false)
        }
    }

    // #27. Guards the `persistEveryBytes` save in `runFetch`: the range index used to be saved
    // only when a fetch ended, so an app killed during a long download lost every byte of it.
    @Test("a long fetch saves its range index while it is still running")
    func longFetchSavesItsIndexWhileRunning() async throws {
        let fake = FakeRangeFetchClient()
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = videoURL()
        let body = patternBody(count: 5 * 1_024 * 1_024)
        await fake.setBehavior(url: url, body: body)
        await fake.setChunking(size: 256 * 1_024, delayNanoseconds: 50_000_000)
        let finished = ChunkTally()

        let read = Task {
            _ = try await store.read(url: url, offset: 0, length: nil)
            finished.append(Data([1]))
        }
        let savedBytes: () -> Int64 = {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            guard let data = files.first(where: { $0.pathExtension == "mp4" }) else { return 0 }
            return RangeIndexPersistence.load(dataURL: data)?.downloadedBytes ?? 0
        }

        #expect(await waitUntil { savedBytes() >= MediaRangeCacheStore.persistEveryBytes })
        #expect(finished.chunkCount == 0, "saved before the fetch ended")
        try await read.value
        #expect(savedBytes() == Int64(body.count))
    }

    // CA-03, CA-16. Guards the `persistEverySeconds` save in `runFetch`: a slow download of a short
    // head (less than `persistEveryBytes`) is saved while it runs, so a reopen after a kill fetches
    // only what is missing instead of the head again from byte 2.
    @Test("a slow short fetch saves its range index each second while it runs")
    func slowFetchSavesItsIndexEachSecond() async throws {
        let fake = FakeRangeFetchClient()
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = videoURL()
        let body = patternBody(count: 600_000)
        await fake.setBehavior(url: url, body: body)
        await fake.setChunking(size: 30_000, delayNanoseconds: 100_000_000)
        let finished = ChunkTally()

        let read = Task {
            _ = try await store.read(url: url, offset: 0, length: nil)
            finished.append(Data([1]))
        }
        let savedBytes: () -> Int64 = {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            guard let data = files.first(where: { $0.pathExtension == "mp4" }) else { return 0 }
            return RangeIndexPersistence.load(dataURL: data)?.downloadedBytes ?? 0
        }

        #expect(await waitUntil { savedBytes() > 0 })
        #expect(finished.chunkCount == 0, "saved before the fetch ended")
        try await read.value
    }

    // CA-14. Guards `runsToEnd` in `runFetch`: an origin without Range sends every body from byte
    // 0, so a download cancelled when AVPlayer stops reading for a while (2 s orphan grace) would
    // start the whole file again at its next read. The download runs once to its end instead.
    @Test("a download from an origin without Range runs to its end after its reader is done")
    func noRangeDownloadRunsToItsEnd() async throws {
        let fake = FakeRangeFetchClient()
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = videoURL()
        let body = patternBody(count: 600_000)
        await fake.setBehavior(url: url, body: body, rangeSupported: false)
        await fake.setChunking(size: 20_000, delayNanoseconds: 100_000_000)
        _ = try await store.read(url: url, offset: 0, length: 2)

        _ = try await store.read(url: url, offset: 100_000, length: 1_000)
        let calls = await fake.callCount()

        let savedBytes: () -> Int64 = {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            guard let data = files.first(where: { $0.pathExtension == "mp4" }) else { return 0 }
            return RangeIndexPersistence.load(dataURL: data)?.downloadedBytes ?? 0
        }
        #expect(await waitUntil(timeout: 8) { savedBytes() == Int64(body.count) }, "downloaded to its end")
        #expect(try await store.read(url: url, offset: 590_000, length: 10_000) == body.subdata(in: 590_000 ..< 600_000))
        #expect(await fake.callCount() == calls, "read from the one download, not fetched again")
    }

    @Test("open-ended local-hit read streams identical bytes in bounded chunks")
    func openEndedLocalHitStreamsIdenticalBytes() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        // Spans several 64 KiB serve chunks, so the chunked local-hit path must
        // deliver it in pieces while producing byte-identical output.
        let body = patternBody(count: 200_000)
        await fake.setBehavior(url: url, body: body)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = try await store.read(url: url, offset: 0, length: body.count)
        #expect(await fake.callCount() == 1)

        let delivered = ChunkTally()
        try await store.serve(
            url: url, offset: 0, length: nil,
            onResponse: { _ in },
            onData: { delivered.append($0) }
        )

        #expect(delivered.bytes == body)
        #expect(delivered.chunkCount > 1)
        #expect(await fake.callCount() == 1)
    }

    @Test("later range overlapping stored bytes fetches only the gap")
    func laterRangeFetchesOnlyTheGap() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 256)
        await fake.setBehavior(url: url, body: body)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = try await store.read(url: url, offset: 0, length: 100)
        let data = try await store.read(url: url, offset: 0, length: 200)

        #expect(data == body.subdata(in: 0 ..< 200))
        #expect(await fake.callCount() == 2)
        #expect(await fake.recordedRanges().last == (100 ..< 200))
    }

    @Test("gap planner splits stored and missing slices")
    func gapPlannerSplitsSlices() {
        let actions = planCacheActions(requestedOffset: 0, requestedLength: 300, fragments: [0 ..< 100, 200 ..< 300])
        #expect(actions == [
            CacheAction(kind: .local, offset: 0, length: 100),
            CacheAction(kind: .remote, offset: 100, length: 100),
            CacheAction(kind: .local, offset: 200, length: 100),
        ])
    }

    @Test("a gap between two stored ranges is fetched and merged")
    func middleGapIsFetchedAndMerged() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 300)
        await fake.setBehavior(url: url, body: body)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = try await store.read(url: url, offset: 0, length: 100)
        _ = try await store.read(url: url, offset: 200, length: 100)
        let data = try await store.read(url: url, offset: 0, length: 300)

        #expect(data == body.subdata(in: 0 ..< 300))
        #expect(await fake.callCount() == 3)
        #expect(await fake.recordedRanges().last == (100 ..< 200))
    }

    @Test("entry survives a new store instance on the same folder")
    func entrySurvivesNewInstance() async throws {
        let folder = testFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = videoURL()
        let body = patternBody(count: 128)
        let firstFake = FakeRangeFetchClient()
        await firstFake.setBehavior(url: url, body: body)
        let first = MediaRangeCacheStore(folder: folder, client: firstFake)
        _ = try await first.read(url: url, offset: 0, length: 128)

        let failingFake = FakeRangeFetchClient()
        await failingFake.enableFailAllCalls()
        let second = MediaRangeCacheStore(folder: folder, client: failingFake)

        let data = try await second.read(url: url, offset: 0, length: 128)
        #expect(data == body)
    }

    @Test("LRU eviction past the limit drops the least recently served entry")
    func lruEviction() async throws {
        let folder = testFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = [videoURL("a.mp4"), videoURL("b.mp4"), videoURL("c.mp4")]
        let firstFake = FakeRangeFetchClient()
        for url in urls {
            await firstFake.setBehavior(url: url, body: patternBody(count: 100))
        }
        let store = MediaRangeCacheStore(folder: folder, maxBytes: 250, client: firstFake)
        for url in urls {
            _ = try await store.read(url: url, offset: 0, length: 100)
        }

        let failingFake = FakeRangeFetchClient()
        await failingFake.enableFailAllCalls()
        let reopened = MediaRangeCacheStore(folder: folder, maxBytes: 250, client: failingFake)
        _ = try await reopened.read(url: urls[1], offset: 0, length: 100)
        _ = try await reopened.read(url: urls[2], offset: 0, length: 100)
        do {
            _ = try await reopened.read(url: urls[0], offset: 0, length: 100)
            Issue.record("oldest entry should have been evicted")
        } catch {
            // Expected: the evicted entry needs the network again.
        }
    }

    @Test("two concurrent readers of one range share a single fetch")
    func concurrentReadersShareOneFetch() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 256)
        await fake.setBehavior(url: url, body: body)
        await fake.setDelay(200_000_000)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        async let first = store.read(url: url, offset: 0, length: 64)
        async let second = store.read(url: url, offset: 0, length: 64)
        let (a, b) = try await (first, second)

        #expect(a == body.subdata(in: 0 ..< 64))
        #expect(b == body.subdata(in: 0 ..< 64))
        #expect(await fake.callCount() == 1)
    }

    @Test("server without Range support falls back to a whole-file save")
    func noRangeFallbackSavesWholeFile() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 100)
        await fake.setBehavior(url: url, body: body, totalLength: 100, rangeSupported: false)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = try await store.read(url: url, offset: 10, length: 10)
        let second = try await store.read(url: url, offset: 30, length: 10)

        #expect(first == body.subdata(in: 10 ..< 20))
        #expect(second == body.subdata(in: 30 ..< 40))
        #expect(await fake.callCount() == 1)
    }

    // CACHE-16
    // Guards `byteRangeAccessSupported: result.rangeSupported` in `runFetch`: nothing is known before the
    // first answer; a 206 records Range support, and a 200 sent despite the Range header records none.
    @Test("the Range-support verdict is recorded from the responses")
    func rangeSupportIsRecordedFromResponses() async throws {
        let fake = FakeRangeFetchClient()
        let supported = videoURL("ranged.mp4")
        let ignored = videoURL("whole.mp4")
        await fake.setBehavior(url: supported, body: patternBody(count: 256))
        await fake.setBehavior(url: ignored, body: patternBody(count: 256), totalLength: 256, rangeSupported: false)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await store.contentInfo(for: supported) == nil, "unknown before the first answer")

        _ = try await store.read(url: supported, offset: 0, length: 64)
        _ = try await store.read(url: ignored, offset: 0, length: 64)

        #expect(await store.contentInfo(for: supported)?.byteRangeAccessSupported == true)
        #expect(await store.contentInfo(for: ignored)?.byteRangeAccessSupported == false)
    }

    // CACHE-18
    // Guards the reader's `leave` and the orphan timer's `fetch.task?.cancel()`: cancelling a warm returns
    // to its caller at once, and with no reader left the upstream fetch it was waiting on is cancelled too.
    @Test("cancelling a warm completes promptly and stops its fetch")
    func cancellingAWarmCompletesPromptlyAndStopsItsFetch() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        await fake.setBehavior(url: url, body: patternBody(count: 256))
        await fake.setDelay(60_000_000_000)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        let warm = Task { try await store.warm(url: url, offset: 0, length: 64) }
        #expect(await waitUntil { await fake.callCount() == 1 })
        let cancelled = Date()
        warm.cancel()
        do {
            _ = try await warm.value
            Issue.record("a cancelled warm should throw")
        } catch {
            #expect(error is CancellationError)
        }

        #expect(Date().timeIntervalSince(cancelled) < 1, "the warm returned without waiting for the origin")
        #expect(await waitUntil { await fake.didObserveCancellation() }, "the fetch itself was cancelled")
    }

    @Test("cancelling a read cancels its fetch")
    func cancelledReadCancelsFetch() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        await fake.setBehavior(url: url, body: patternBody(count: 256))
        await fake.setDelay(60_000_000_000)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        let task = Task { try await store.read(url: url, offset: 0, length: 64) }
        #expect(await waitUntil { await fake.callCount() == 1 })
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("cancelled read should throw")
        } catch {
            #expect(error is CancellationError)
        }
        // With no reader left, the fetch is cancelled after the store's grace (2 s).
        #expect(await waitUntil { await fake.didObserveCancellation() })
    }

    // Fails if a fetch whose last reader completes its window gets no orphan timer: the arm in
    // `deliver` (R9-02). The cancelled reader's own `leave` arms a timer that the join cancels.
    @Test("a fetch whose last reader completed is cancelled after the grace; the others keep reading")
    func completedLastReaderLeavesNoRunawayFetch() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 4_000)
        await fake.setBehavior(url: url, body: body)
        await fake.setChunking(size: 100, delayNanoseconds: 100_000_000)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        let toEnd = Task { try await store.read(url: url, offset: 0, length: nil) }
        #expect(await waitUntil { await fake.callCount() == 1 })
        let bounded = Task { try await store.read(url: url, offset: 0, length: 250) }
        // Let the bounded read join, then drop the to-end reader.
        try await Task.sleep(nanoseconds: 50_000_000)
        toEnd.cancel()

        #expect(try await bounded.value == body.subdata(in: 0 ..< 250))
        #expect(await fake.callCount() == 1)
        // The whole file would take 4 s. With no reader left, the fetch stops after the 2 s grace.
        #expect(await waitUntil { await fake.didObserveCancellation() })
    }

    // Guards the `tail` resume at the end of the `length == nil` branch in `serve`:
    // an open-ended read that joins an in-flight bounded warm must continue past
    // the warm's window once the total is known, not return a clean EOF there.
    // The single line this protects is the `tail = ...` resume: reverting it to
    // an unconditional return leaves the reader with exactly the warm's 512 KiB,
    // so `data == body` fails.
    @Test("open-ended read joining a bounded warm continues to the real end")
    func openEndedReadJoiningBoundedWarmContinuesPastWarmBoundary() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let total: Int64 = 1_048_576
        let warmLength: Int64 = 524_288
        let body = patternBody(count: Int(total))
        await fake.setBehavior(url: url, body: body)
        // Hold the headers back so the open-ended read joins the warm's fetch
        // while its cursor is still at 0.
        await fake.setDelay(200_000_000)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        async let warm = store.warm(url: url, offset: 0, length: Int(warmLength))
        #expect(await waitUntil { await fake.callCount() == 1 })
        async let full = store.read(url: url, offset: 0, length: nil)
        let (_, data) = try await (warm, full)

        #expect(data == body)
        let expected: [Range<Int64>?] = [0 ..< warmLength, warmLength ..< total]
        #expect(await fake.recordedRanges() == expected)
    }

    @Test("process-wide one store per folder")
    func sharedStorePerFolder() async {
        let folder = testFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = MediaRangeCacheStore.shared(folder: folder)
        let second = MediaRangeCacheStore.shared(folder: folder)
        #expect(first === second)
        #expect(MediaRangeCacheStore.shared(folder: testFolder()) !== first)
    }

    @Test("read past a known end finishes empty without fetching")
    func outOfRangeReadFinishesEmpty() async throws {
        let fake = FakeRangeFetchClient()
        let url = videoURL()
        let body = patternBody(count: 100)
        await fake.setBehavior(url: url, body: body, totalLength: 100)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = try await store.read(url: url, offset: 0, length: 10)
        let data = try await store.read(url: url, offset: 200, length: 10)

        #expect(data.isEmpty)
        #expect(await fake.callCount() == 1)
    }

    @Test("index merges adjacent fragments into one")
    func indexMergesAdjacentFragments() {
        var index = RangeIndexStore()
        index.addFragment(offset: 0, length: 100)
        index.addFragment(offset: 100, length: 50)
        index.addFragment(offset: 300, length: 10)

        #expect(index.fragments.count == 2)
        #expect(index.fragments.first == RangeFragment(offset: 0, length: 150))
    }

    @Test("recording content info never truncates stored bytes")
    func contentInfoNeverTruncates() {
        let folder = testFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = CachedMediaFile(dataURL: folder.appendingPathComponent("clip.media"))
        let bytes = patternBody(count: 100)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try! file.write(bytes, at: 0)
        file.updateContentInfo(MediaContentInfo(contentType: "public.mpeg-4", contentLength: 50, byteRangeAccessSupported: true))

        #expect(file.index.contentInfo?.contentLength == 50)
        #expect(file.read(offset: 0, length: 100) == bytes)
    }

    @Test("content-range total parsing")
    func parsesContentRangeTotal() {
        #expect(parseTotalLength(fromContentRange: "bytes 0-99/1234") == 1234)
        #expect(parseTotalLength(fromContentRange: "bytes */1234") == 1234)
        #expect(parseTotalLength(fromContentRange: nil) == nil)
        #expect(parseTotalLength(fromContentRange: "bytes 0-99/*") == nil)
    }

    @Test("fetchable MIME gate rejects page markup")
    func mimeGateRejectsMarkup() {
        #expect(isCacheable(mimeType: "video/mp4"))
        #expect(isCacheable(mimeType: "application/octet-stream"))
        #expect(isCacheable(mimeType: nil))
        #expect(!isCacheable(mimeType: "text/html"))
    }

    // Guards the WebM exclusion in `isCacheable(mimeType:)`: AVFoundation has
    // no WebM decoder, so a cached WebM entry fails every playback with
    // -11829 until LRU-evicted. The gate refuses to persist it.
    @Test("WebM is never cached; iOS-playable video still is")
    func webmIsNeverCached() {
        #expect(!isCacheable(mimeType: "video/webm"))
        #expect(!isCacheable(mimeType: "Video/WebM; codecs=\"vp9\""))
        #expect(isCacheable(mimeType: "video/mp4"))
    }

    @Test("MIME type maps to the AVFoundation UTI")
    func mimeTypeMapsToUTI() {
        let bin = URL(string: "https://cdn.example.com/clip.bin")!
        #expect(mediaCacheUTI(forMimeType: "video/mp4", url: bin) == "public.mpeg-4")
        #expect(mediaCacheUTI(forMimeType: "application/octet-stream", url: bin) == "public.mpeg-4")
        let mov = URL(string: "https://cdn.example.com/clip.mov?sig=1")!
        #expect(mediaCacheUTI(forMimeType: "application/octet-stream", url: mov) == "com.apple.quicktime-movie")
    }

    // Guards the signing filter in `mediaCacheIdentity(for:)`.
    @Test("two signatures of the same URL share one entry")
    func twoSignaturesShareOneEntry() async throws {
        let fake = FakeRangeFetchClient()
        let first = URL(string: "https://cdn.example.com/video.mp4?X-Amz-Signature=aaa&X-Amz-Expires=60")!
        let second = URL(string: "https://cdn.example.com/video.mp4?X-Amz-Signature=bbb&X-Amz-Expires=90")!
        let body = patternBody(count: 256)
        await fake.setBehavior(url: first, body: body)
        await fake.setBehavior(url: second, body: body)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = try await store.read(url: first, offset: 0, length: 64)
        let replay = try await store.read(url: second, offset: 0, length: 64)

        #expect(replay == body.subdata(in: 0 ..< 64))
        #expect(await fake.callCount() == 1)

        // Azure SAS: a re-signed URL usually differs in `st`/`sv` as well as `sig`.
        let sasFirst = URL(string: "https://cdn.example.com/sas.mp4?sv=2021-08-06&st=2026-11-01T00%3A00Z&se=2026-11-02&sp=r&sig=aaa")!
        let sasSecond = URL(string: "https://cdn.example.com/sas.mp4?sv=2022-11-02&st=2026-11-03T00%3A00Z&se=2026-11-04&sp=r&sig=bbb")!
        await fake.setBehavior(url: sasFirst, body: body)
        await fake.setBehavior(url: sasSecond, body: body)
        _ = try await store.read(url: sasFirst, offset: 0, length: 64)
        let sasReplay = try await store.read(url: sasSecond, offset: 0, length: 64)

        #expect(sasReplay == body.subdata(in: 0 ..< 64))
        #expect(await fake.callCount() == 2)
    }

    // Guards `resetIfTotalLengthChanged(to:)` in `fetchAndStore`.
    @Test("a file replaced behind a new signature drops the old bytes")
    func replacedFileDropsOldBytes() async throws {
        let fake = FakeRangeFetchClient()
        let first = URL(string: "https://cdn.example.com/video.mp4?sig=aaa")!
        let second = URL(string: "https://cdn.example.com/video.mp4?sig=bbb")!
        let old = patternBody(count: 256)
        let new = Data(repeating: 0xEE, count: 300)
        await fake.setBehavior(url: first, body: old)
        await fake.setBehavior(url: second, body: new)
        let (store, folder) = makeStore(fake: fake)
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = try await store.read(url: first, offset: 0, length: 128)
        let tail = try await store.read(url: second, offset: 128, length: 64)
        let whole = try await store.read(url: second, offset: 0, length: 300)

        #expect(tail == new.subdata(in: 128 ..< 192))
        // The old 0..<128 is gone: the whole read is the new file, fetched again from 0.
        #expect(whole == new)
        #expect(await fake.recordedRanges().filter { $0?.lowerBound == 0 }.count == 2)
    }

    @Test("a query that selects different bytes keeps its own entry")
    func contentQueryKeepsItsOwnEntry() {
        let low = URL(string: "https://cdn.example.com/video.mp4?quality=low&token=a")!
        let high = URL(string: "https://cdn.example.com/video.mp4?quality=high&token=a")!
        #expect(mediaCacheKey(for: low) != mediaCacheKey(for: high))
        // The kept query keeps its encoding: a server reading `+` as a space sees two files.
        let encoded = URL(string: "https://cdn.example.com/video.mp4?q=a%2Bb&sig=1")!
        let plus = URL(string: "https://cdn.example.com/video.mp4?q=a+b&sig=2")!
        #expect(mediaCacheIdentity(for: encoded) == "https://cdn.example.com/video.mp4?q=a%2Bb")
        #expect(mediaCacheKey(for: encoded) != mediaCacheKey(for: plus))
    }

    // Guards the stream path checks in `MediaResourceLoader.isCacheable(_:)`.
    @Test("HLS bypasses the cache")
    func hlsBypassesTheCache() {
        let hls = URL(string: "https://cdn.example.com/live/index.m3u8?token=a")!
        #expect(!MediaResourceLoader.isCacheable(hls))
        #expect(!MediaResourceLoader.isCacheable(URL(string: "https://cdn.example.com/dash/stream.mpd")!))
        #expect(!MediaResourceLoader.isCacheable(URL(string: "https://cdn.example.com/smooth/video.ism/Manifest")!))
        #expect(MediaResourceLoader.isCacheable(URL(string: "https://cdn.example.com/video.mp4")!))
        let item = MediaResourceLoader().playerItem(for: hls)
        #expect((item?.asset as? AVURLAsset)?.url == hls)
    }
}

// MARK: - HTTP status

/// Answers every request with a 404 HTML page.
private final class NotFoundProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("<html>not found</html>".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: - Chunked delegate fetch stubs

/// Locked box for stub-protocol state: `URLProtocol` callbacks are synchronous
/// while tests configure before fetching, so stub state crosses concurrency
/// domains.
private final class StubState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

/// Serves a canned 206 body split across several spaced `didLoad` calls, so
/// the delegate receives multiple chunks the way a real network delivers them.
private final class ChunkedBodyProtocol: URLProtocol {
    static let body = StubState(Data())
    static let chunkSize = StubState(16_384)
    static let gapSeconds = StubState(0.005)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.body.get()
        let total = body.count
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "video/mp4",
                "Content-Range": "bytes 0-\(total - 1)/\(total)",
                "Content-Length": "\(total)",
            ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Synchronous and spaced: each `didLoad` is a separate delegate
        // delivery, and the gaps keep the session from coalescing them.
        var offset = 0
        let size = Self.chunkSize.get()
        while offset < body.count {
            Thread.sleep(forTimeInterval: Self.gapSeconds.get())
            let end = min(offset + size, body.count)
            client?.urlProtocol(self, didLoad: body.subdata(in: offset ..< end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Answers 206 headers, sends one chunk, then hangs until the task is
/// cancelled, so a test can prove that stopping iteration cancels the network
/// task.
private final class SlowThenHangingProtocol: URLProtocol {
    static let stopLoadingSeen = StubState(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.stopLoadingSeen.set(false)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "video/mp4",
                "Content-Range": "bytes 0-1023/1000000",
            ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 0xAB, count: 1024))
        // Never finishes: the only way out is task cancellation.
    }

    override func stopLoading() {
        Self.stopLoadingSeen.set(true)
    }
}

/// Never answers at all, so a test can cancel while parked in the response wait.
private final class NeverRespondingProtocol: URLProtocol {
    static let stopLoadingSeen = StubState(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.stopLoadingSeen.set(false)
    }

    override func stopLoading() {
        Self.stopLoadingSeen.set(true)
    }
}

@Suite("Media range fetch client", .tags(.media, .unit))
struct URLSessionRangeFetchClientTests {
    // Guards `rangeFetchRequest`: every fetch carries the AppleCoreMedia
    // User-Agent so `Vary: User-Agent` CDNs (ImageKit) serve playable MP4,
    // and the Range formatting is unchanged by the extraction.
    @Test("built range requests identify as AppleCoreMedia")
    func rangeRequestsIdentifyAsAppleCoreMedia() {
        let url = URL(string: "https://cdn.example.com/video.mp4")!
        let bounded = rangeFetchRequest(url: url, range: 0 ..< 10)
        #expect(bounded.value(forHTTPHeaderField: "User-Agent")?.contains("AppleCoreMedia") == true)
        #expect(bounded.value(forHTTPHeaderField: "Range") == "bytes=0-9")

        let openEnded = rangeFetchRequest(url: url, range: 100 ..< Int64.max)
        #expect(openEnded.value(forHTTPHeaderField: "User-Agent")?.contains("AppleCoreMedia") == true)
        #expect(openEnded.value(forHTTPHeaderField: "Range") == "bytes=100-")

        let whole = rangeFetchRequest(url: url, range: nil)
        #expect(whole.value(forHTTPHeaderField: "User-Agent")?.contains("AppleCoreMedia") == true)
        #expect(whole.value(forHTTPHeaderField: "Range") == nil)
    }

    // Guards the status check that runs before the MIME gate in `URLSessionRangeFetchClient.fetch`.
    @Test("an HTTP error page fails with its status, not as unsupported markup")
    func httpErrorFailsWithItsStatus() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NotFoundProtocol.self]
        let client = URLSessionRangeFetchClient(session: URLSession(configuration: configuration))

        do {
            _ = try await client.fetch(url: URL(string: "https://cdn.example.com/missing.mp4")!, range: 0 ..< 2)
            Issue.record("expected the fetch to fail")
        } catch {
            let nsError = error as NSError
            #expect(nsError.domain == MediaResourceLoader.httpStatusErrorDomain)
            #expect(nsError.code == 404)
        }
    }

    @Test("chunked delivery reassembles the exact bytes across many chunks")
    func chunkedDeliveryReassemblesExactBytes() async throws {
        let body = Data((0 ..< 200_000).map { UInt8($0 % 251) })
        ChunkedBodyProtocol.body.set(body)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkedBodyProtocol.self]
        let client = URLSessionRangeFetchClient(session: URLSession(configuration: configuration))

        let result = try await client.fetch(url: URL(string: "https://cdn.example.com/clip.mp4")!, range: 0 ..< 200_000)

        #expect(result.rangeSupported)
        #expect(result.totalLength == 200_000)
        #expect(result.contentType == "video/mp4")
        var received = Data()
        var chunkCount = 0
        for try await chunk in result.chunks {
            chunkCount += 1
            received.append(chunk)
        }
        #expect(received == body)
        #expect(chunkCount > 1)
    }

    @Test("stopping iteration cancels the in-flight network task")
    func stoppingIterationCancelsNetworkTask() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SlowThenHangingProtocol.self]
        let client = URLSessionRangeFetchClient(session: URLSession(configuration: configuration))

        do {
            let result = try await client.fetch(url: URL(string: "https://cdn.example.com/clip.mp4")!, range: 0 ..< 1_000_000)
            for try await _ in result.chunks {
                break
            }
        }
        #expect(await waitUntil { SlowThenHangingProtocol.stopLoadingSeen.get() })
    }

    @Test("cancelling during the response wait fails promptly with cancellation")
    func cancellingDuringResponseWaitFails() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NeverRespondingProtocol.self]
        let client = URLSessionRangeFetchClient(session: URLSession(configuration: configuration))

        let task = Task { try await client.fetch(url: URL(string: "https://cdn.example.com/clip.mp4")!, range: 0 ..< 10) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected the cancelled fetch to throw")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(await waitUntil { NeverRespondingProtocol.stopLoadingSeen.get() })
    }
}
