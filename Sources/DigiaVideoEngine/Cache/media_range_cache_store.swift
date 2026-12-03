// Derived from VIMediaCache (MIT), Copyright (c) 2016 Vito Zhang <vvitozhang@gmail.com>.
//
// The MIT License (MIT)
// Copyright (c) 2016 Vito Zhang <vvitozhang@gmail.com>
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.

import CryptoKit
import Foundation
import UIKit
import UniformTypeIdentifiers

/// Stable cache identity for a URL: the hex SHA-256 of its absolute string.
internal func mediaCacheKey(for url: URL) -> String {
    SHA256.hash(data: Data(mediaCacheIdentity(for: url).utf8))
        .map { String(format: "%02x", $0) }
        .joined()
}

/// Query parameters that sign or expire a URL without changing the bytes it
/// names. Matched case-insensitively; a trailing `*` matches a prefix. Byte-identical to
/// Android's `MEDIA_CACHE_SIGNING_QUERY_PARAMS` (media-cache `MediaCacheKeys.kt`).
internal let mediaCacheSigningQueryParams: [String] = [
    "x-amz-*",
    "x-goog-*",
    "signature",
    "expires",
    "key-pair-id",
    "policy",
    "sig",
    "se",
    "st",
    "sp",
    "sv",
    "sr",
    "spr",
    "skoid",
    "sktid",
    "skt",
    "ske",
    "sks",
    "skv",
    "ss",
    "srt",
    "sip",
    "rscc",
    "rscd",
    "rsce",
    "rscl",
    "rsct",
    "token",
    "googleaccessid",
]

private func isMediaCacheSigningParam(_ name: Substring) -> Bool {
    guard !name.isEmpty else { return false }
    let lower = name.lowercased()
    return mediaCacheSigningQueryParams.contains { pattern in
        pattern.hasSuffix("*") ? lower.hasPrefix(pattern.dropLast()) : lower == pattern
    }
}

/// The URL a cache entry is keyed by: the URL with its signing and expiry query
/// parameters removed, so two signatures of the same file share one entry.
/// Works on the raw query segments, as Android's `mediaCacheKey` does: every
/// other parameter is kept in order with its original encoding, because it may
/// select different bytes (`q=a%2Bb` and `q=a+b` stay two entries).
internal func mediaCacheIdentity(for url: URL) -> String {
    mediaCacheIdentity(of: url.absoluteString)
}

/// The same identity for a raw URL string, exactly as Android's `mediaCacheKey(String)` and the backend's
/// `mediaCacheKey` compute it. Public so the SDK can look up a backend-made poster by the video's key.
public func mediaCacheIdentity(of raw: String) -> String {
    guard let queryStart = raw.firstIndex(of: "?") else { return raw }
    let fragmentStart = raw[queryStart...].firstIndex(of: "#")
    let queryEnd = fragmentStart ?? raw.endIndex
    let kept = raw[raw.index(after: queryStart) ..< queryEnd]
        .split(separator: "&", omittingEmptySubsequences: false)
        .filter { segment in
            !isMediaCacheSigningParam(segment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        }
    let query = kept.joined(separator: "&")
    let head = String(raw[..<queryStart])
    let tail = fragmentStart.map { String(raw[$0...]) } ?? ""
    return query.isEmpty ? head + tail : head + "?" + query + tail
}

private final class DataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
    }

    var collected: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// One network fetch of an entry's byte window, shared by every reader that
/// continues it. Confined to `MediaRangeCacheStore`'s isolation.
private final class SharedFetch {
    let id: UInt64
    let key: String
    let start: Int64
    /// Exclusive end of the fetched window; nil = to end of resource.
    let windowEnd: Int64?
    /// The next byte this fetch delivers.
    var cursor: Int64
    var readers: [UInt64: FetchReader] = [:]
    var task: Task<Void, Never>?
    var orphanTimer: Task<Void, Never>?
    /// Set when the fetch was cancelled or ended: it takes no new readers.
    var closed = false
    /// The origin ignores Range and sends the whole body: the fetch downloads the file once, to
    /// its end, even while nobody reads (AVPlayer reads in bursts), until its item is let go
    /// (`abandonUnreadFetches`). Each new fetch of such an origin would start again from byte 0.
    var runsToEnd = false

    init(id: UInt64, key: String, start: Int64, windowEnd: Int64?) {
        self.id = id
        self.key = key
        self.start = start
        self.windowEnd = windowEnd
        self.cursor = start
    }
}

/// One read on a shared fetch: the window it still needs and where its bytes go.
/// Resumed exactly once. Confined to `MediaRangeCacheStore`'s isolation.
private final class FetchReader {
    let id: UInt64
    var next: Int64
    let end: Int64?
    let onResponse: @Sendable (MediaContentInfo) -> Void
    let onData: @Sendable (Data) -> Void
    var emitted: Int64 = 0
    var continuation: CheckedContinuation<Int64, any Error>?

    init(id: UInt64, next: Int64, end: Int64?, onResponse: @escaping @Sendable (MediaContentInfo) -> Void, onData: @escaping @Sendable (Data) -> Void) {
        self.id = id
        self.next = next
        self.end = end
        self.onResponse = onResponse
        self.onData = onData
    }

    func resume(with result: Result<Int64, any Error>) {
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}

private final class StoreRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var stores: [String: MediaRangeCacheStore] = [:]

    func store(folder: URL, maxBytes: Int64) -> MediaRangeCacheStore {
        let key = folder.standardizedFileURL.path + "#" + String(maxBytes)
        lock.lock()
        defer { lock.unlock() }
        if let existing = stores[key] {
            return existing
        }
        let created = MediaRangeCacheStore(folder: folder, maxBytes: maxBytes)
        stores[key] = created
        // Process-wide stores live as long as the process: the observer is never removed.
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { _ in
            Task { await created.persistActive() }
        }
        return created
    }
}

/// Process-wide range cache: one store per folder. The player reads through
/// this store; stored ranges are served from disk and missing ranges are
/// fetched with HTTP Range and written as they arrive, so one download serves
/// both playback and caching. Partial files are valid entries. Servers without
/// Range support fall back to a whole-file save.
///
/// All state lives on this actor, so every file access runs off the main
/// thread and concurrent readers of one URL share a single fetch per range.
public actor MediaRangeCacheStore {
    public static let defaultMaxBytes: Int64 = 256 * 1_024 * 1_024

    private static let registry = StoreRegistry()

    /// The process-wide store for `folder` (created on first use). Direct
    /// `init` is for tests; production always goes through here so a second
    /// store can never be opened on the same folder.
    public static func shared(
        folder: URL? = nil,
        maxBytes: Int64 = MediaRangeCacheStore.defaultMaxBytes
    ) -> MediaRangeCacheStore {
        let resolved = folder ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tech.digia.engage.media", isDirectory: true)
        return registry.store(folder: resolved, maxBytes: maxBytes)
    }

    private let folder: URL
    private let maxBytes: Int64
    private let client: any RangeFetchClient
    private var files: [String: CachedMediaFile] = [:]
    /// The URL of each entry this process opened, for `debugEntries`; the index does not keep it.
    private var debugURLs: [String: URL] = [:]
    private var fetches: [UInt64: SharedFetch] = [:]
    /// Source of fetch and reader ids. Never reused, unlike an `ObjectIdentifier`, so a queued
    /// `leave` can't reach a newer fetch or reader allocated at a freed one's address.
    private var lastID: UInt64 = 0
    /// Serves and fetches running per key; an entry in use is never evicted.
    private var active: [String: Int] = [:]
    /// How long a fetch keeps running after its last reader left. AVPlayer cancels its first
    /// to-end request part way and opens a new one where it stopped (0.5 s later in the R8-05
    /// simulator run); that request continues this fetch instead of fetching the bytes again.
    private static let orphanGraceNanoseconds: UInt64 = 2_000_000_000

    /// Local-hit disk reads are split into chunks of at most this size, so serving a fully
    /// cached video never holds the whole file in memory at once. Matches the 64 KiB batching
    /// `URLSessionRangeFetchClient.streamResponse` uses for network chunks
    /// (`range_fetch_engine.swift`).
    private static let localReadChunkBytes: Int64 = 64 * 1_024

    /// A running fetch saves its entry's range index after every this many bytes it wrote, or
    /// after `persistEverySeconds` with bytes unsaved, so an app killed part way through a
    /// download keeps what it downloaded (only the bytes since the last save are lost, not the
    /// whole fetch). The time rule covers a slow download of a short head.
    internal static let persistEveryBytes: Int64 = 2 * 1_024 * 1_024
    internal static let persistEverySeconds: TimeInterval = 1

    public init(folder: URL, maxBytes: Int64 = MediaRangeCacheStore.defaultMaxBytes, client: (any RangeFetchClient)? = nil) {
        self.folder = folder
        self.maxBytes = max(maxBytes, 1)
        self.client = client ?? URLSessionRangeFetchClient()
    }

    /// Stored playback metadata without creating any files. Used to fill the
    /// content-information request before the first byte is read.
    public func contentInfo(for url: URL) -> MediaContentInfo? {
        let key = mediaCacheKey(for: url)
        if let entry = files[key] {
            return Self.playable(entry.index.contentInfo, url: url)
        }
        let dataURL = folder.appendingPathComponent(Self.fileName(for: url, key: key))
        guard FileManager.default.fileExists(atPath: dataURL.path) else { return nil }
        return Self.playable(RangeIndexPersistence.load(dataURL: dataURL)?.contentInfo, url: url)
    }

    /// An entry stored before generic MIME types were mapped (`mediaCacheUTI`) says `public.data`,
    /// which AVFoundation will not open: it is answered as the mapping would answer it now.
    private static func playable(_ info: MediaContentInfo?, url: URL) -> MediaContentInfo? {
        guard var info, info.contentType == UTType.data.identifier else { return info }
        info.contentType = mediaCacheUTI(forMimeType: nil, url: url)
        return info
    }

    /// Reads `length` bytes from `offset` (nil = to end of resource).
    internal func read(url: URL, offset: Int64, length: Int?) async throws -> Data {
        let collector = DataCollector()
        try await serve(url: url, offset: offset, length: length, onResponse: { _ in }, onData: { collector.append($0) })
        return collector.collected
    }

    /// Warms a range into the cache, discarding the bytes.
    public func warm(url: URL, offset: Int64, length: Int?) async throws {
        try await serve(url: url, offset: offset, length: length, onResponse: { _ in }, onData: { _ in })
    }

    /// Serves a range progressively: stored bytes are emitted from disk and
    /// missing bytes are fetched and written as they arrive. `onData` receives
    /// exactly the requested window, in order. Cancelling the caller's task
    /// ends this read; the fetch it was on keeps running for other readers (see
    /// `fetchRemote`).
    internal func serve(
        url: URL,
        offset: Int64,
        length: Int?,
        onResponse: @escaping @Sendable (MediaContentInfo) -> Void,
        onData: @escaping @Sendable (Data) -> Void
    ) async throws {
        try Task.checkCancellation()
        let key = mediaCacheKey(for: url)
        let entry = try resolveEntry(url: url, key: key)
        retain(key)
        defer { release(key) }
        touch(entry)
        VideoEngineDebug.log("cache read \(VideoEngineDebug.describe(url)) from=\(offset) length=\(length.map(String.init) ?? "end") stored=\(entry.index.downloadedBytes)")

        let start = max(0, offset)
        if let info = Self.playable(entry.index.contentInfo, url: url) {
            onResponse(info)
        }
        // An open-ended read that joins an in-flight bounded fetch keeps that
        // fetch's window; the fetch can then finish cleanly at its boundary
        // with only part of the resource delivered. `tail` resumes such a
        // reader to the real end instead of returning a short clean EOF.
        // Bounded warm-only callers never enter this branch, so they are
        // unaffected.
        var tail: (cursor: Int64, remaining: Int64)?
        if length == nil, !entry.index.contentInfo.hasKnownLengthOrMissing {
            // Total unknown: emit the stored run from `start`, then fetch the
            // tail open-ended. (A stored info with unknown length counts as
            // "unknown" here; the fetch upgrades it when the total arrives.)
            let prefixEnd = entry.index.contiguousEnd(from: start)
            if prefixEnd > start, let prefix = entry.read(offset: start, length: prefixEnd - start), !prefix.isEmpty {
                onData(prefix)
            }
            let fetchOffset = max(start, prefixEnd)
            let fetched = try await fetchRemote(url: url, key: key, offset: fetchOffset, length: nil, onResponse: onResponse, onData: onData)
            if let total = entry.index.contentInfo?.contentLength, total >= 0, fetchOffset + fetched < total {
                tail = (fetchOffset + fetched, total - (fetchOffset + fetched))
            } else {
                entry.persist()
                evictIfNeeded()
                return
            }
        }

        var remaining: Int64
        if let tail {
            remaining = tail.remaining
        } else if let length {
            guard length > 0 else { return }
            remaining = Int64(length)
        } else {
            let total = entry.index.contentInfo?.contentLength ?? MediaContentInfo.unknownLength
            guard total >= 0 else { return }
            remaining = max(Int64(0), total - start)
            guard remaining > 0 else { return }
        }
        if let total = entry.index.contentInfo?.contentLength, total >= 0 {
            remaining = min(remaining, max(Int64(0), total - start))
            guard remaining > 0 else { return }
        }

        var cursor = tail?.cursor ?? start
        serveLoop: while remaining > 0 {
            try Task.checkCancellation()
            let actions = planCacheActions(
                requestedOffset: cursor,
                requestedLength: remaining,
                fragments: entry.index.storedRanges
            )
            guard let first = actions.first else { break }
            switch first.kind {
            case .local:
                // Bounded reads: a fully cached multi-MB video must not be loaded
                // in one allocation. Each chunk is seeked explicitly, so the
                // concatenation delivered via `onData` is byte-for-byte the
                // single-shot read this replaced.
                let wanted = first.length ?? remaining
                var served: Int64 = 0
                while served < wanted {
                    try Task.checkCancellation()
                    let size = min(wanted - served, Self.localReadChunkBytes)
                    guard let chunk = entry.read(offset: first.offset + served, length: size), !chunk.isEmpty else {
                        entry.removeFragments(overlapping: first.offset + served ..< first.offset + wanted)
                        break
                    }
                    onData(chunk)
                    served += Int64(chunk.count)
                    if Int64(chunk.count) < size {
                        entry.removeFragments(overlapping: first.offset + served ..< first.offset + wanted)
                        break
                    }
                }
                guard served > 0 else { continue }
                cursor += served
                remaining -= served
            case .remote:
                let fetched = try await fetchRemote(
                    url: url,
                    key: key,
                    offset: first.offset,
                    length: first.length,
                    onResponse: onResponse,
                    onData: onData
                )
                if fetched == 0 {
                    break serveLoop
                }
                cursor += fetched
                remaining -= fetched
            }
        }
        entry.persist()
        evictIfNeeded()
    }

    // MARK: - Private

    private static func fileName(for url: URL, key: String) -> String {
        let candidate = url.pathExtension
        let isSafe = !candidate.isEmpty
            && candidate.count <= 8
            && candidate.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains)
        return "\(key).\(isSafe ? candidate : "media")"
    }

    private func resolveEntry(url: URL, key: String) throws -> CachedMediaFile {
        if let entry = files[key] {
            return entry
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let entry = CachedMediaFile(dataURL: folder.appendingPathComponent(Self.fileName(for: url, key: key)))
        files[key] = entry
        debugURLs[key] = url
        return entry
    }

    private func touch(_ entry: CachedMediaFile) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: entry.dataURL.path)
    }

    private func retain(_ key: String) {
        active[key, default: 0] += 1
    }

    private func release(_ key: String) {
        let count = active[key, default: 0] - 1
        if count > 0 {
            active[key] = count
            return
        }
        active[key] = nil
        // No serve or fetch is using this entry: drop its file handle so idle
        // entries don't pile up FDs toward iOS's 256 soft limit. The handle
        // reopens lazily on next access; bytes and index are untouched.
        files[key]?.close()
    }

    /// Whether the entry for `url` currently holds its OS file handle. Test hook.
    internal func isHandleOpen(for url: URL) -> Bool {
        files[mediaCacheKey(for: url)]?.isHandleOpen ?? false
    }

    /// Fetches one missing range and returns the number of requested-window bytes
    /// emitted via `onData`. A fetch of this entry whose next byte is `offset` is
    /// continued instead of fetching again: that covers concurrent readers of one
    /// range, and a request opened where a cancelled one stopped. A reader that is
    /// cancelled leaves the fetch; the fetch is cancelled only when no reader is
    /// left for `orphanGraceNanoseconds`.
    private func fetchRemote(
        url: URL,
        key: String,
        offset: Int64,
        length: Int64?,
        onResponse: @escaping @Sendable (MediaContentInfo) -> Void,
        onData: @escaping @Sendable (Data) -> Void
    ) async throws -> Int64 {
        try Task.checkCancellation()
        // An origin without Range sends every body from byte 0: a read anywhere ahead of a running
        // fetch waits for it instead of downloading the file again.
        let noRange = files[key]?.index.contentInfo.map { !$0.byteRangeAccessSupported } ?? false
        let fetch = fetches.values.first { candidate in
            candidate.key == key && !candidate.closed
                && (candidate.cursor == offset || (noRange && candidate.cursor <= offset))
                && (candidate.windowEnd.map { $0 > offset } ?? true)
        } ?? startFetch(url: url, key: key, offset: offset, length: noRange ? nil : length)
        let reader = FetchReader(id: nextID(), next: offset, end: length.map { offset + $0 }, onResponse: onResponse, onData: onData)
        let fetchID = fetch.id
        let readerID = reader.id
        return try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int64, any Error>) in
                    reader.continuation = continuation
                    fetch.readers[readerID] = reader
                    fetch.orphanTimer?.cancel()
                    fetch.orphanTimer = nil
                }
            },
            onCancel: {
                Task { await self.leave(fetchID: fetchID, readerID: readerID) }
            }
        )
    }

    private func startFetch(url: URL, key: String, offset: Int64, length: Int64?) -> SharedFetch {
        let fetch = SharedFetch(id: nextID(), key: key, start: offset, windowEnd: length.map { offset + $0 })
        let fetchID = fetch.id
        fetches[fetchID] = fetch
        retain(key)
        fetch.task = Task {
            await self.runFetch(fetchID: fetchID, url: url)
        }
        return fetch
    }

    /// A cancelled reader stops receiving bytes. The fetch goes on for the
    /// readers still on it; with none left it is cancelled after the grace.
    private func leave(fetchID: UInt64, readerID: UInt64) {
        guard let fetch = fetches[fetchID], let reader = fetch.readers.removeValue(forKey: readerID) else { return }
        reader.resume(with: .failure(CancellationError()))
        armOrphanTimerIfIdle(fetch)
    }

    private func nextID() -> UInt64 {
        lastID += 1
        return lastID
    }

    /// Called whenever a reader leaves a fetch, by cancelling or by completing its window:
    /// with none left, the fetch is cancelled after the grace unless a reader joins first.
    private func armOrphanTimerIfIdle(_ fetch: SharedFetch) {
        guard fetch.readers.isEmpty, !fetch.closed, !fetch.runsToEnd else { return }
        let fetchID = fetch.id
        fetch.orphanTimer?.cancel()
        fetch.orphanTimer = Task {
            try? await Task.sleep(nanoseconds: Self.orphanGraceNanoseconds)
            guard !Task.isCancelled else { return }
            self.cancelIfOrphaned(fetchID: fetchID)
        }
    }

    private func cancelIfOrphaned(fetchID: UInt64) {
        guard let fetch = fetches[fetchID], fetch.readers.isEmpty else { return }
        fetch.closed = true
        fetch.task?.cancel()
    }

    /// Performs the fetch: records metadata, writes bytes as they arrive (never
    /// exceeding the per-entry cap), and hands each reader the bytes of its own
    /// window. A server that ignores Range answers 200 with the whole body, which
    /// is saved as one complete file. Local I/O failures degrade to pass-through
    /// serving instead of failing playback, and mark the entry unwritable so
    /// later fetches skip persisting it. With no reader left, the fetch stops
    /// at the first byte that is already stored.
    private func runFetch(fetchID: UInt64, url: URL) async {
        guard let fetch = fetches[fetchID] else { return }
        guard let entry = files[fetch.key] else {
            finish(fetch, error: URLError(.unknown))
            return
        }
        let offset = fetch.start
        do {
            let headerRange: Range<Int64>? = fetch.windowEnd.map { offset ..< $0 } ?? offset ..< Int64.max
            VideoEngineDebug.log("cache fetch \(VideoEngineDebug.describe(url)) from=\(offset)\(fetch.windowEnd.map { " to=\($0)" } ?? "")")
            let result = try await client.fetch(url: url, range: headerRange)
            MediaResourceLoader.setUnreachable(url, false)
            VideoEngineDebug.log("cache response \(VideoEngineDebug.describe(url)) range=\(result.rangeSupported) total=\(result.totalLength.map(String.init) ?? "unknown") type=\(result.contentType ?? "none")")
            // No Content-Length and no Content-Range total: such a video is never cached. The URL
            // is remembered for the session; its player item plays the origin directly
            // (`DigiaVideoPlayer` swaps a failed cache item for one, `playerItem(for:)` builds one).
            guard let total = result.totalLength, total >= 0 else {
                MediaResourceLoader.markSizeUnknown(url)
                VideoEngineDebug.log("cache: \(VideoEngineDebug.describe(url)) has no size, played from the network uncached")
                throw URLError(.resourceUnavailable)
            }
            entry.resetIfTotalLengthChanged(to: total)
            let received = MediaContentInfo(
                contentType: mediaCacheUTI(forMimeType: result.contentType, url: url),
                contentLength: total,
                byteRangeAccessSupported: result.rangeSupported
            )
            entry.updateContentInfo(received)
            let info = Self.playable(entry.index.contentInfo, url: url) ?? received
            for reader in fetch.readers.values {
                reader.onResponse(info)
            }

            var cursor = result.rangeSupported ? offset : 0
            fetch.cursor = cursor
            if !result.rangeSupported, fetch.windowEnd == nil {
                fetch.runsToEnd = true
                fetch.orphanTimer?.cancel()
                fetch.orphanTimer = nil
            }
            var writable = entry.isWritable && entry.maxStoredEnd <= maxBytes
            var unsaved: Int64 = 0
            var savedAt = ProcessInfo.processInfo.systemUptime
            for try await chunk in result.chunks {
                try Task.checkCancellation()
                guard !chunk.isEmpty else { continue }
                let chunkStart = cursor
                cursor += Int64(chunk.count)
                if writable {
                    if entry.maxStoredEnd + Int64(chunk.count) <= maxBytes {
                        do {
                            try entry.write(chunk, at: chunkStart)
                            unsaved += Int64(chunk.count)
                            let now = ProcessInfo.processInfo.systemUptime
                            if unsaved >= Self.persistEveryBytes || now - savedAt >= Self.persistEverySeconds {
                                entry.persist()
                                unsaved = 0
                                savedAt = now
                            }
                        } catch {
                            // Local I/O failure (ENOSPC, purged Caches dir): stop
                            // persisting this entry but keep serving the bytes
                            // already fetched from the network.
                            writable = false
                            entry.markUnwritable()
                        }
                    } else {
                        writable = false
                    }
                }
                fetch.cursor = cursor
                deliver(chunk, at: chunkStart, to: fetch)
                if let windowEnd = fetch.windowEnd, cursor >= windowEnd {
                    break
                }
                if fetch.readers.isEmpty, !fetch.runsToEnd, entry.index.contiguousEnd(from: cursor) > cursor {
                    break
                }
            }
            entry.persist()
            VideoEngineDebug.log("cache fetch done \(VideoEngineDebug.describe(url)) through=\(cursor)")
            finish(fetch, error: nil)
        } catch {
            entry.persist()
            if LoadingRequestWorker.isNetworkFault(error) { MediaResourceLoader.setUnreachable(url, true) }
            if !(error is CancellationError) {
                VideoEngineDebug.log("cache fetch failed \(VideoEngineDebug.describe(url)): \(error.localizedDescription)")
            }
            finish(fetch, error: error)
        }
    }

    /// Hands each reader the part of `chunk` inside its window, in order. A
    /// reader whose window is complete is finished with what it received.
    private func deliver(_ chunk: Data, at chunkStart: Int64, to fetch: SharedFetch) {
        let chunkEnd = chunkStart + Int64(chunk.count)
        var completedReader = false
        for (readerID, reader) in fetch.readers {
            guard reader.next >= chunkStart, reader.next < chunkEnd else { continue }
            let sliceEnd = reader.end.map { min(chunkEnd, $0) } ?? chunkEnd
            if sliceEnd > reader.next {
                reader.onData(chunk.subdata(in: Int(reader.next - chunkStart) ..< Int(sliceEnd - chunkStart)))
                reader.emitted += sliceEnd - reader.next
                reader.next = sliceEnd
            }
            if let end = reader.end, reader.next >= end {
                fetch.readers[readerID] = nil
                reader.resume(with: .success(reader.emitted))
                completedReader = true
            }
        }
        if completedReader {
            armOrphanTimerIfIdle(fetch)
        }
    }

    /// Ends a fetch: every reader still on it gets what it received, or the
    /// fetch's error.
    private func finish(_ fetch: SharedFetch, error: (any Error)?) {
        fetches[fetch.id] = nil
        fetch.closed = true
        fetch.orphanTimer?.cancel()
        fetch.orphanTimer = nil
        release(fetch.key)
        let readers = fetch.readers.values
        fetch.readers.removeAll()
        for reader in readers {
            if let error {
                reader.resume(with: .failure(error))
            } else {
                reader.resume(with: .success(reader.emitted))
            }
        }
    }

    /// Ends the fetches of `url` nobody reads: a whole-file download of an origin without Range
    /// (`runsToEnd`) whose item was let go. A fetch with a reader goes on.
    internal func abandonUnreadFetches(url: URL) {
        let key = mediaCacheKey(for: url)
        for fetch in fetches.values where fetch.key == key && fetch.readers.isEmpty && !fetch.closed {
            fetch.closed = true
            fetch.task?.cancel()
        }
    }

    /// Saves the range index of every entry a read or fetch is using. The app going to the
    /// background calls it (`shared` observes it), since the app may then be killed with no
    /// further warning.
    public func persistActive() {
        for key in active.keys { files[key]?.persist() }
    }

    private func evictIfNeeded() {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var entries: [(URL, Int64, Date)] = []
        var totalBytes: Int64 = 0
        for url in urls {
            let name = url.lastPathComponent
            guard !name.hasSuffix(".idx") && !name.hasSuffix(".tmp") else { continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                values.isRegularFile == true
            else {
                continue
            }
            let size = Int64(values.fileSize ?? 0)
            totalBytes += size
            entries.append((url, size, values.contentModificationDate ?? .distantPast))
        }
        guard totalBytes > maxBytes else { return }
        entries.sort { $0.2 < $1.2 }
        let keyByName: [String: String] = Dictionary(
            uniqueKeysWithValues: files.map { (entryFileName(forKey: $0.key) ?? "", $0.key) }
        )
        for (url, size, _) in entries where totalBytes > maxBytes {
            let entryKey = keyByName[url.lastPathComponent]
            if let entryKey, active[entryKey, default: 0] > 0 {
                continue
            }
            if let entryKey, let entry = files[entryKey] {
                entry.close()
                files[entryKey] = nil
            }
            guard (try? fileManager.removeItem(at: url)) != nil else { continue }
            try? fileManager.removeItem(at: RangeIndexPersistence.indexURL(forDataURL: url))
            totalBytes -= size
        }
    }

    // MARK: - Debug

    /// The cache's size limit in bytes.
    public var debugMaxBytes: Int64 { maxBytes }

    /// Every file in the cache folder, newest first. Reads the folder and the range indexes; for
    /// a debug screen, not for a render path.
    public func debugEntries() -> [MediaCacheDebugEntry] {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        return urls.compactMap { dataURL -> MediaCacheDebugEntry? in
            let name = dataURL.lastPathComponent
            guard !name.hasSuffix(".idx"), !name.hasSuffix(".tmp"),
                  let values = try? dataURL.resourceValues(forKeys: Set(keys)), values.isRegularFile == true
            else { return nil }
            let key = dataURL.deletingPathExtension().lastPathComponent
            let index = files[key]?.index ?? RangeIndexPersistence.load(dataURL: dataURL)
            let info = index?.contentInfo
            return MediaCacheDebugEntry(
                fileName: name,
                url: debugURLs[key]?.absoluteString,
                contentType: info?.contentType,
                totalBytes: info.flatMap { $0.hasKnownLength ? $0.contentLength : nil },
                storedBytes: index?.downloadedBytes ?? 0,
                rangeSupported: info?.byteRangeAccessSupported,
                rangeCount: index?.fragments.count ?? 0,
                modified: values.contentModificationDate,
                inUse: active[key, default: 0] > 0)
        }
        .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    /// Deletes one entry (its data and index). False when a read or fetch is using it.
    @discardableResult
    public func debugRemove(fileName: String) -> Bool {
        let key = (fileName as NSString).deletingPathExtension
        guard active[key, default: 0] == 0 else { return false }
        files[key]?.close()
        files[key] = nil
        let dataURL = folder.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: dataURL)
        try? FileManager.default.removeItem(at: RangeIndexPersistence.indexURL(forDataURL: dataURL))
        VideoEngineDebug.log("cache debug remove \(fileName)")
        return true
    }

    /// Deletes every entry nothing is using. Answers how many were deleted and how many were kept
    /// because they were in use.
    @discardableResult
    public func debugRemoveAll() -> (removed: Int, inUse: Int) {
        var removed = 0
        var inUse = 0
        for entry in debugEntries() {
            if debugRemove(fileName: entry.fileName) { removed += 1 } else { inUse += 1 }
        }
        return (removed, inUse)
    }

    private func entryFileName(forKey key: String) -> String? {
        files[key].map { $0.dataURL.lastPathComponent }
    }
}

private extension Optional where Wrapped == MediaContentInfo {
    var hasKnownLengthOrMissing: Bool {
        switch self {
        case .none:
            return false
        case .some(let info):
            return info.hasKnownLength
        }
    }
}
