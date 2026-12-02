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

import Foundation

/// Extracts the total length from a `Content-Range` header value such as
/// `bytes 0-99/1234` (or `bytes */1234` for 416 responses). Nil when unknown.
internal func parseTotalLength(fromContentRange value: String?) -> Int64? {
    guard let value, let slash = value.lastIndex(of: "/") else { return nil }
    let total = value[value.index(after: slash)...].trimmingCharacters(in: .whitespaces)
    guard total != "*" else { return nil }
    return Int64(total)
}

/// One network fetch: response metadata plus the body as a throwing stream so
/// playback can start while bytes are still arriving. A `rangeSupported` false
/// value means the server ignored the Range header and sent the whole body.
public struct RangeFetchResponse: Sendable {
    public var contentType: String?
    public var totalLength: Int64?
    public var rangeSupported: Bool
    public var chunks: AsyncThrowingStream<Data, any Error>

    public init(
        contentType: String?,
        totalLength: Int64?,
        rangeSupported: Bool,
        chunks: AsyncThrowingStream<Data, any Error>
    ) {
        self.contentType = contentType
        self.totalLength = totalLength
        self.rangeSupported = rangeSupported
        self.chunks = chunks
    }
}

/// Injectable fetch layer for the range cache. Production uses
/// `URLSessionRangeFetchClient`; tests substitute a fake.
public protocol RangeFetchClient: Sendable {
    /// Fetches `range` (nil = whole resource, upperBound `.max` = open-ended).
    func fetch(url: URL, range: Range<Int64>?) async throws -> RangeFetchResponse
}

private final class FetchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var producer: Task<Void, Never>?
    private var sessionTask: URLSessionTask?

    func set(producer: Task<Void, Never>?, sessionTask: URLSessionTask?) {
        lock.lock()
        defer { lock.unlock() }
        self.producer = producer
        self.sessionTask = sessionTask
    }

    func cancelAll() {
        lock.lock()
        defer { lock.unlock() }
        producer?.cancel()
        sessionTask?.cancel()
    }
}

/// User-Agent sent on every range fetch. CDNs that vary their response on
/// `Vary: User-Agent` (ImageKit is the known case) serve an iOS-unplayable
/// `video/webm` to CFNetwork's default UA but playable MP4 to AVPlayer's own
/// `AppleCoreMedia/...` UA, so identify the same way AVPlayer does. No
/// de_workspace#181 doc pins a different value (the `DigiaEngage/1.0 (...)`
/// convention in ai_docs covers image loads only), and a Digia-only value
/// would keep getting the WebM response.
internal let rangeFetchUserAgent = "AppleCoreMedia/1.0"

/// Builds the request for one fetch. Pure (no network) so tests can assert
/// the headers the engine sends.
internal func rangeFetchRequest(url: URL, range: Range<Int64>?) -> URLRequest {
    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue(rangeFetchUserAgent, forHTTPHeaderField: "User-Agent")
    if let range {
        if range.upperBound == Int64.max {
            request.setValue("bytes=\(range.lowerBound)-", forHTTPHeaderField: "Range")
        } else {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        }
    }
    return request
}

/// Default `RangeFetchClient` over `URLSession`. Cancelling the caller's task
/// cancels the underlying URLSession task.
public final class URLSessionRangeFetchClient: RangeFetchClient, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: configuration)
        }
    }

    public func fetch(url: URL, range: Range<Int64>?) async throws -> RangeFetchResponse {
        let request = rangeFetchRequest(url: url, range: range)
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        // An error status is reported as itself, before the MIME gate (an error page is
        // usually HTML), so the player item's error tells the caller what the server said.
        guard (200 ..< 300).contains(http.statusCode) || http.statusCode == 416 else {
            bytes.task.cancel()
            throw NSError(domain: MediaResourceLoader.httpStatusErrorDomain, code: http.statusCode)
        }
        let mimeType = http.mimeType
        guard isCacheable(mimeType: mimeType) else {
            bytes.task.cancel()
            throw URLError(.unsupportedURL)
        }
        switch http.statusCode {
        case 206:
            let total = parseTotalLength(fromContentRange: http.value(forHTTPHeaderField: "Content-Range"))
            return streamResponse(
                bytes: bytes,
                contentType: mimeType,
                totalLength: total,
                rangeSupported: true
            )
        case 200:
            let totalLength = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
            return streamResponse(
                bytes: bytes,
                contentType: mimeType,
                totalLength: totalLength,
                rangeSupported: range == nil
            )
        case 416:
            bytes.task.cancel()
            let total = parseTotalLength(fromContentRange: http.value(forHTTPHeaderField: "Content-Range"))
            return RangeFetchResponse(
                contentType: mimeType,
                totalLength: total,
                rangeSupported: true,
                chunks: AsyncThrowingStream { $0.finish() }
            )
        default:
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
    }

    private func streamResponse(
        bytes: URLSession.AsyncBytes,
        contentType: String?,
        totalLength: Int64?,
        rangeSupported: Bool
    ) -> RangeFetchResponse {
        let sessionTask = bytes.task
        let cancellation = FetchCancellation()
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(of: Data.self)
        continuation.onTermination = { _ in cancellation.cancelAll() }
        let producer = Task<Void, Never> {
            do {
                var batch = Data()
                batch.reserveCapacity(64 * 1_024)
                for try await byte in bytes {
                    batch.append(byte)
                    if batch.count >= 64 * 1_024 {
                        continuation.yield(batch)
                        batch = Data()
                        batch.reserveCapacity(64 * 1_024)
                    }
                }
                if !batch.isEmpty {
                    continuation.yield(batch)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        cancellation.set(producer: producer, sessionTask: sessionTask)
        return RangeFetchResponse(
            contentType: contentType,
            totalLength: totalLength,
            rangeSupported: rangeSupported,
            chunks: stream
        )
    }
}
