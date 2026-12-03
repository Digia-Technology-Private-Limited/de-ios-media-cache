import AVFoundation
import Foundation
import Network
import Testing
import UIKit

@testable import DigiaVideoEngine

extension Tag {
    /// Real `AVPlayer`s on the simulator: slower, so the fast unit run can skip them.
    @Tag static var device: Self
}

/// A real HTTP origin on 127.0.0.1, so both the range cache's session and AVPlayer's own loader
/// (which a `URLProtocol` never reaches, so an HLS stream needs this) read from it. It answers
/// `Range` requests with a 206, as a CDN does, logs the paths asked for, and can be stopped.
final class LocalOrigin: @unchecked Sendable {
    /// One request the origin received: the path and its `Range` header, if any.
    struct Request: Equatable, Sendable {
        let path: String
        let range: String?
    }

    enum Reply: Sendable {
        case body(Data, contentType: String)
        case status(Int)
        /// Reads the request, then closes the connection with no response.
        case drop
        /// A 200 with the whole body and no Content-Length, whatever the `Range`: the body ends
        /// when the connection closes, as a chunked origin that ignores ranges serves it.
        case unsized(Data, contentType: String)
        /// A 200 with the whole body and its Content-Length, whatever the `Range`: an origin
        /// without range support. Sent in 16 KiB pieces 50 ms apart, so a download takes a while.
        case noRange(Data, contentType: String)
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "engine-tests.local-origin")
    private let lock = NSLock()
    private var replies: [String: Reply] = [:]
    private var hits: [String: Int] = [:]
    private var requestLog: [Request] = []
    private var port: UInt16 = 0

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws {
        let started = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard started.claim() else { return }
                    if let self {
                        self.lock.withLock { self.port = self.listener.port?.rawValue ?? 0 }
                        self.log("listening")
                    }
                    continuation.resume()
                case let .failed(error):
                    guard started.claim() else { self?.log("listener failed: \(error)"); return }
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
    }

    /// Stops listening: every later request fails to connect.
    func stop() {
        listener.cancel()
    }

    /// A fresh folder on the origin, so paths never leak across tests: `folder/name`.
    func folder() -> String { UUID().uuidString }

    func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(lock.withLock { port })/\(path)")!
    }

    func set(_ reply: Reply, for path: String) {
        lock.withLock { replies["/" + path] = reply }
    }

    /// Every request received, in arrival order.
    var requests: [Request] { lock.withLock { requestLog } }

    func requests(for path: String) -> Int {
        lock.withLock { hits["/" + path] ?? 0 }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [weak self] data, _, done, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil {
                    self.log("dropped before a full request (\(buffer.count) bytes, done \(done), error \(String(describing: error)))")
                    connection.cancel()
                } else {
                    self.receive(connection, buffer: buffer)
                }
                return
            }
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            self.respond(to: head, on: connection)
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        let path = parts.count > 1 ? String(parts[1]) : "/"
        let isHead = parts.first == "HEAD"
        let range = lines.first { $0.lowercased().hasPrefix("range:") }
            .map { $0.dropFirst("range:".count).trimmingCharacters(in: .whitespaces) }
        let reply = lock.withLock { () -> Reply? in
            hits[path, default: 0] += 1
            requestLog.append(Request(path: path, range: range))
            return replies[path]
        }
        if case .drop? = reply {
            connection.cancel()
            return
        }
        var status = 404
        var headers: [String: String] = [:]
        var body = Data()
        switch reply {
        case let .body(data, contentType)?:
            status = 200
            body = data
            headers["Content-Type"] = contentType
            headers["Accept-Ranges"] = "bytes"
            if let slice = Self.byteRange(range, count: data.count) {
                status = 206
                body = data.subdata(in: slice)
                headers["Content-Range"] = "bytes \(slice.lowerBound)-\(slice.upperBound - 1)/\(data.count)"
            }
        case let .status(code)?:
            status = code
        case let .unsized(data, contentType)?, let .noRange(data, contentType)?:
            status = 200
            body = data
            headers["Content-Type"] = contentType
        case .drop?, nil:
            break
        }
        if status == 404 { log("404 \(lines.first ?? "")") }
        if case .unsized? = reply {} else { headers["Content-Length"] = "\(body.count)" }
        headers["Connection"] = "close"
        var text = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "\r\n"
        var out = Data(text.utf8)
        if case .noRange? = reply, !isHead {
            sendSlowly(out + body, on: connection)
            return
        }
        if !isHead { out.append(body) }
        connection.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            if let error { self?.log("send failed for \(lines.first ?? ""): \(error)") }
            connection.cancel()
        })
    }

    /// Sends `data` in 16 KiB pieces, 50 ms apart, then closes.
    private func sendSlowly(_ data: Data, on connection: NWConnection) {
        let piece = data.prefix(16 * 1_024)
        let rest = data.dropFirst(piece.count)
        connection.send(content: piece, completion: .contentProcessed { [weak self] error in
            guard error == nil, !rest.isEmpty, let self else { return connection.cancel() }
            self.queue.asyncAfter(deadline: .now() + 0.05) { self.sendSlowly(Data(rest), on: connection) }
        })
    }

    /// R3-03: the port and what went wrong, so a device-test timeout can be traced to its origin.
    private func log(_ message: String) {
        print("[LocalOrigin :\(lock.withLock { port })] \(message)")
    }

    /// The satisfiable slice of a `bytes=a-b` or `bytes=a-` header, nil without one.
    private static func byteRange(_ header: String?, count: Int) -> Range<Int>? {
        guard let header, header.hasPrefix("bytes=") else { return nil }
        let bounds = header.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let lower = Int(bounds[0]), lower < count else { return nil }
        let upper = Int(bounds[1]).map { min($0 + 1, count) } ?? count
        return lower < upper ? lower ..< upper : nil
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
}

/// One device test's world: a local origin serving the Test Kit movie, a fresh range cache in a
/// temporary folder, and items that read through it.
@MainActor
final class DeviceRig {
    let origin: LocalOrigin
    let store: MediaRangeCacheStore
    let loader: MediaResourceLoader
    private let cacheFolder: URL
    private let movie: Data

    private init(origin: LocalOrigin, folder: URL, movie: Data, maxBytes: Int64) {
        self.origin = origin
        cacheFolder = folder
        self.movie = movie
        store = MediaRangeCacheStore(folder: folder, maxBytes: maxBytes)
        loader = MediaResourceLoader(store: store)
    }

    static func make(maxBytes: Int64 = MediaRangeCacheStore.defaultMaxBytes) async throws -> DeviceRig {
        let workspace = try #require(EngineTestkit.workspaceURL())
        let movie = try Data(contentsOf: workspace.appendingPathComponent("testkit/mock-server/assets/movie.mp4"))
        let origin = try LocalOrigin()
        try await origin.start()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("engine-device-\(UUID().uuidString)")
        return DeviceRig(origin: origin, folder: folder, movie: movie, maxBytes: maxBytes)
    }

    /// The Test Kit movie (320x240, 12.6 s) at a fresh URL.
    func movieURL(_ name: String = "movie.mp4", contentType: String = "video/mp4") -> URL {
        let path = "\(origin.folder())/\(name)"
        origin.set(.body(movie, contentType: contentType), for: path)
        return origin.url(path)
    }

    /// The Test Kit movie with no Content-Length and no range support (`LocalOrigin.Reply.unsized`).
    func unsizedMovieURL() -> URL {
        let path = "\(origin.folder())/movie.mp4"
        origin.set(.unsized(movie, contentType: "video/mp4"), for: path)
        return origin.url(path)
    }

    /// A file of `Resources/media` from an origin that ignores Range (`LocalOrigin.Reply.noRange`).
    func noRangeResourceURL(_ name: String) throws -> URL {
        let file = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "media"))
        let path = "\(origin.folder())/\(name)"
        origin.set(.noRange(try Data(contentsOf: file), contentType: "video/mp4"), for: path)
        return origin.url(path)
    }

    /// Serves the Test Kit movie again at `url` (after `drop(_:)`).
    func restore(_ url: URL) {
        origin.set(.body(movie, contentType: "video/mp4"), for: String(url.path.dropFirst()))
    }

    /// Closes every later connection to `url` with no response: the origin unreachable.
    func drop(_ url: URL) {
        origin.set(.drop, for: String(url.path.dropFirst()))
    }

    /// A file of `Resources/media` at a fresh URL.
    func resourceURL(_ name: String, contentType: String = "video/mp4") throws -> URL {
        let file = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "media"))
        let path = "\(origin.folder())/\(name)"
        origin.set(.body(try Data(contentsOf: file), contentType: contentType), for: path)
        return origin.url(path)
    }

    /// Warms the first `bytes` of `url` into the rig's store.
    @discardableResult
    func warm(_ url: URL, bytes: Int) async -> Int {
        await warmVideoBytes(url.absoluteString, bytes: bytes, store: store)
    }

    func stopOrigin() { origin.stop() }

    /// Every request the origin received, in arrival order.
    var requests: [LocalOrigin.Request] { origin.requests }

    /// A URL the origin answers with `status`.
    func statusURL(_ status: Int, name: String = "movie.mp4") -> URL {
        let path = "\(origin.folder())/\(name)"
        origin.set(.status(status), for: path)
        return origin.url(path)
    }

    /// A URL whose connection the origin closes with no response.
    func dropURL() -> URL {
        let path = "\(origin.folder())/clip.mp4"
        origin.set(.drop, for: path)
        return origin.url(path)
    }

    /// Bytes served as an mp4 that no decoder can read.
    func corruptURL() -> URL {
        let path = "\(origin.folder())/corrupt.mp4"
        origin.set(.body(Data((0..<64 * 1_024).map { UInt8(truncatingIfNeeded: $0 &* 7919) }), contentType: "video/mp4"), for: path)
        return origin.url(path)
    }

    /// A 6 s VOD HLS stream of three 2 s segments (`Resources/hls`, cut from the movie at 160x120).
    func hlsURL() throws -> URL {
        let folder = origin.folder()
        for name in ["seg0.ts", "seg1.ts", "seg2.ts"] {
            let file = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "hls"))
            origin.set(.body(try Data(contentsOf: file), contentType: "video/mp2t"), for: "\(folder)/\(name)")
        }
        let playlist = try #require(Bundle.module.url(forResource: "index", withExtension: "m3u8", subdirectory: "hls"))
        origin.set(.body(try Data(contentsOf: playlist), contentType: "application/vnd.apple.mpegurl"), for: "\(folder)/index.m3u8")
        return origin.url("\(folder)/index.m3u8")
    }

    /// An item reading through the range cache (a stream bypasses it, as in production).
    func item(_ url: URL) -> AVPlayerItem {
        loader.playerItem(for: url) ?? AVPlayerItem(url: url)
    }

    func pool(maxPlayers: Int, makePlayer: (@MainActor (AVPlayerItem) -> DigiaVideoPlayer)? = nil) -> VideoPlayerPool {
        VideoPlayerPool(
            maxPlayers: maxPlayers,
            makeItem: { [unowned self] in self.item($0) },
            releaseItem: { [loader] in loader.cancelLoading(for: $0) },
            makePlayer: makePlayer ?? { item in
                let player = DigiaVideoPlayer(player: AVPlayer(playerItem: item))
                player.output = .pixelBuffers
                return player
            })
    }

    func end() {
        loader.cancelAll()
        origin.stop()
        try? FileManager.default.removeItem(at: cacheFolder)
    }
}

/// Everything a player tells, in order, with the playhead at each first frame.
@MainActor
final class EventLog: DigiaVideoPlayerObserver {
    enum Event: Equatable {
        case firstFrame(width: Int, height: Int, rotation: Int)
        case playing(Bool)
        case ended
        case failed(VideoFailure)
        case reset(String?)
    }

    private(set) var events: [Event] = []
    private(set) var firstFramePositionsMs: [Int64] = []
    private(set) var newFrames = 0

    /// Observes `player`, and counts its new frames in `.pixelBuffers`.
    init(_ player: DigiaVideoPlayer) {
        player.add(observer: self)
        player.onNewFrame = { [weak self] in self?.newFrames += 1 }
    }

    var firstFrames: [Event] { events.filter { if case .firstFrame = $0 { true } else { false } } }
    var failures: [VideoFailure] { events.compactMap { if case let .failed(f) = $0 { f } else { nil } } }
    var ended: Bool { events.contains(.ended) }

    func videoPlayer(_ player: DigiaVideoPlayer, firstFrameWidth width: Double, height: Double, rotation: Int, durationMs: Int64?) {
        events.append(.firstFrame(width: Int(width), height: Int(height), rotation: rotation))
        firstFramePositionsMs.append(player.positionMs)
    }
    func videoPlayer(_ player: DigiaVideoPlayer, isPlaying: Bool) { events.append(.playing(isPlaying)) }
    func videoPlayerDidEnd(_ player: DigiaVideoPlayer) { events.append(.ended) }
    func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) { events.append(.failed(failure)) }
    func videoPlayer(_ player: DigiaVideoPlayer, didResetTo url: URL?) {
        events.append(.reset(url.map { MediaResourceLoader.originURL(from: $0)?.lastPathComponent ?? $0.lastPathComponent }))
    }
}

/// A window on screen holding `layer`, so it can become ready for display.
@MainActor
func hostLayer(_ layer: AVPlayerLayer) -> UIWindow {
    let frame = CGRect(x: 0, y: 0, width: 320, height: 240)
    let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        .map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
    window.frame = frame
    let root = UIViewController()
    window.rootViewController = root
    layer.frame = frame
    root.view.layer.addSublayer(layer)
    window.isHidden = false
    return window
}

/// Waits on the real clock for real playback; `timeout` is generous because the simulator is slow.
@MainActor
func waitForPlayback(timeout: TimeInterval = 15, _ condition: () -> Bool) async -> Bool {
    await waitUntilEngine(timeout: timeout, condition: condition)
}
