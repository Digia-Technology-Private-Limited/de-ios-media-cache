import Foundation

/// Read-only views of the engine for a host's debug screen (the MediaHub test apps' Video Debug).
/// Nothing here changes playback by itself; the actions a debug screen takes are the engine's own
/// public entry points (`borrow`, `giveBack`, `onMemoryPressure`, `onBackground`, ...).
///
/// The host SDK registers its process pool and cache store (`register`) in debug builds only. A
/// release host never registers, so `pool` and `store` stay nil and `log` costs one locked read.
public enum VideoEngineDebug {
    /// A host that wants the engine's debug lines sets a sink. Lines are short and carry no
    /// credentials; signed URL query parameters are left out (`describe`).
    public static var logSink: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.sink } }
        set { state.withLock { $0.sink = newValue } }
    }

    /// The process pool the host SDK registered, if any.
    public static var pool: VideoPlayerPool? { state.withLock { $0.pool } }

    /// The process cache store the host SDK registered, if any.
    public static var store: MediaRangeCacheStore? { state.withLock { $0.store } }

    /// Called once by the host SDK for its process pool and store. The pool is held weakly.
    public static func register(pool: VideoPlayerPool, store: MediaRangeCacheStore) {
        state.withLock {
            $0.pool = pool
            $0.store = store
        }
    }

    /// Sends one line to the sink. The message is built only when a sink is set.
    static func log(_ message: @autoclosure () -> String) {
        guard let sink = logSink else { return }
        sink(message())
    }

    /// A URL as a debug line shows it: scheme, host and path, no query.
    static func describe(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.path }
        if components.query != nil { components.query = "…" }
        return components.string ?? url.path
    }

    private struct State {
        var sink: (@Sendable (String) -> Void)?
        weak var pool: VideoPlayerPool?
        var store: MediaRangeCacheStore?
    }

    private static let state = Locked(State())

    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func withLock<T>(_ body: (inout Value) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }
}

/// One moment of a `VideoPlayerPool`, for a debug screen.
public struct VideoPoolDebugSnapshot: Sendable {
    public struct Player: Sendable, Identifiable {
        public enum State: String, Sendable {
            /// At least one surface holds it.
            case held
            /// Given back while the pool was over its size: destroyed after `parkSeconds`.
            case parked
            /// Given back within the pool's size, still with its item.
            case idle
            /// Given back and idle for `parkSeconds` (or the app went to the background): its item
            /// was let go, so it holds no decoder and downloads nothing.
            case idleStopped
        }

        public var id: String { "\(state.rawValue)-\(key)-\(index)" }
        public let index: Int
        public let key: String
        public let url: String
        /// The rank of every current hold (`PoolPriority` names), highest first. Empty unless held.
        public let ranks: [String]
        public let state: State
        public let playing: Bool
        public let muted: Bool
        public let positionMs: Int64
        public let durationMs: Int64?
        public let ownsSound: Bool
    }

    /// The pool's size: players kept beyond it are parked, then destroyed.
    public let maxPlayers: Int
    public let players: [Player]
    /// Why the sound owner holds the sound (`user` / `authored`); nil when nobody does.
    public let soundReason: String?
    /// The owner is a showing whose player is not in this pool's lists (should not happen).
    public let soundOwnerOutsidePool: Bool
}

/// One file in a `MediaRangeCacheStore`, for a debug screen.
public struct MediaCacheDebugEntry: Sendable, Identifiable {
    public var id: String { fileName }
    public let fileName: String
    /// The URL, when this process opened the entry; the index does not store it.
    public let url: String?
    public let contentType: String?
    /// The resource's full length; nil when the origin never said.
    public let totalBytes: Int64?
    /// Bytes stored on disk (the sum of the stored ranges).
    public let storedBytes: Int64
    /// What the origin answered about Range; nil before any response.
    public let rangeSupported: Bool?
    public let rangeCount: Int
    public let modified: Date?
    /// A read or fetch is using it now: removing it is refused.
    public let inUse: Bool

    public var isComplete: Bool { totalBytes.map { $0 > 0 && storedBytes >= $0 } ?? false }
}
