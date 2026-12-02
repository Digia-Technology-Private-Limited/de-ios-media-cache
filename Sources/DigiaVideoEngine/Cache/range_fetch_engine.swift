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
    private var sessionTask: URLSessionTask?

    func set(sessionTask: URLSessionTask?) {
        lock.lock()
        defer { lock.unlock() }
        self.sessionTask = sessionTask
    }

    func cancelAll() {
        lock.lock()
        defer { lock.unlock() }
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

/// Bridges `URLSessionDataDelegate` callbacks, which arrive as OS-sized `Data`
/// chunks, into the `AsyncThrowingStream` contract the cache store consumes.
/// All mutable state is guarded by `lock`: delegate callbacks arrive on the
/// session's delegate queue while `fetch` and stream termination run elsewhere.
private final class RangeFetchDataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var streamContinuation: AsyncThrowingStream<Data, any Error>.Continuation?
    private var task: URLSessionDataTask?
    private var responseSettled = false
    private var streamSettled = false

    /// Hands the delegate the continuations to feed and the task to cancel.
    /// Returns false when the wait was already cancelled (`cancelWait` ran
    /// first); the caller must then not resume the task.
    func attach(
        response: CheckedContinuation<HTTPURLResponse, Error>,
        stream: AsyncThrowingStream<Data, any Error>.Continuation,
        task: URLSessionDataTask
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.task = task
        guard !responseSettled else { return false }
        responseContinuation = response
        streamContinuation = stream
        return true
    }

    /// Unblocks a `fetch` parked in the response wait with `CancellationError`
    /// and stops the in-flight task. Exactly-once via `responseSettled`, so a
    /// later `didCompleteWithError` cannot resume the same continuation twice.
    func cancelWait() {
        lock.lock()
        let continuation: CheckedContinuation<HTTPURLResponse, Error>?
        if responseSettled {
            continuation = nil
        } else {
            responseSettled = true
            continuation = responseContinuation
            responseContinuation = nil
        }
        let task = task
        lock.unlock()
        task?.cancel()
        continuation?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        guard !responseSettled else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        responseSettled = true
        let continuation = responseContinuation
        responseContinuation = nil
        lock.unlock()
        guard let http = response as? HTTPURLResponse else {
            continuation?.resume(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        continuation?.resume(returning: http)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let continuation = streamSettled ? nil : streamContinuation
        lock.unlock()
        continuation?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let pendingResponse: CheckedContinuation<HTTPURLResponse, Error>?
        if responseSettled {
            pendingResponse = nil
        } else {
            responseSettled = true
            pendingResponse = responseContinuation
            responseContinuation = nil
        }
        let pendingStream: AsyncThrowingStream<Data, any Error>.Continuation?
        if streamSettled {
            pendingStream = nil
        } else {
            streamSettled = true
            pendingStream = streamContinuation
            streamContinuation = nil
        }
        lock.unlock()
        if let pendingResponse {
            // Headers never arrived: surface the task's own error.
            pendingResponse.resume(throwing: error ?? URLError(.badServerResponse))
        } else if let pendingStream {
            if let error {
                pendingStream.finish(throwing: error)
            } else {
                pendingStream.finish()
            }
        }
        session.finishTasksAndInvalidate()
    }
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
        try Task.checkCancellation()
        let request = rangeFetchRequest(url: url, range: range)
        // A per-fetch session delivers OS-sized `Data` chunks straight to the
        // delegate instead of one byte per async hop (`AsyncBytes`). It copies
        // this client's configuration, so injected test protocol classes and
        // cache policies still apply, and it is invalidated when the task ends.
        let delegate = RangeFetchDataDelegate()
        let delegateSession = URLSession(configuration: session.configuration, delegate: delegate, delegateQueue: nil)
        let task = delegateSession.dataTask(with: request)
        let cancellation = FetchCancellation()
        cancellation.set(sessionTask: task)
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(of: Data.self)
        continuation.onTermination = { _ in cancellation.cancelAll() }
        let http: HTTPURLResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (responseContinuation: CheckedContinuation<HTTPURLResponse, Error>) in
                guard delegate.attach(response: responseContinuation, stream: continuation, task: task) else {
                    task.cancel()
                    delegateSession.finishTasksAndInvalidate()
                    responseContinuation.resume(throwing: CancellationError())
                    return
                }
                task.resume()
            }
        } onCancel: {
            delegate.cancelWait()
        }
        // An error status is reported as itself, before the MIME gate (an error page is
        // usually HTML), so the player item's error tells the caller what the server said.
        guard (200 ..< 300).contains(http.statusCode) || http.statusCode == 416 else {
            task.cancel()
            throw NSError(domain: MediaResourceLoader.httpStatusErrorDomain, code: http.statusCode)
        }
        let mimeType = http.mimeType
        guard isCacheable(mimeType: mimeType) else {
            task.cancel()
            throw URLError(.unsupportedURL)
        }
        switch http.statusCode {
        case 206:
            let total = parseTotalLength(fromContentRange: http.value(forHTTPHeaderField: "Content-Range"))
            return RangeFetchResponse(
                contentType: mimeType,
                totalLength: total,
                rangeSupported: true,
                chunks: stream
            )
        case 200:
            let totalLength = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
            return RangeFetchResponse(
                contentType: mimeType,
                totalLength: totalLength,
                rangeSupported: range == nil,
                chunks: stream
            )
        case 416:
            task.cancel()
            continuation.finish()
            let total = parseTotalLength(fromContentRange: http.value(forHTTPHeaderField: "Content-Range"))
            return RangeFetchResponse(
                contentType: mimeType,
                totalLength: total,
                rangeSupported: true,
                chunks: stream
            )
        default:
            task.cancel()
            throw URLError(.badServerResponse)
        }
    }
}
