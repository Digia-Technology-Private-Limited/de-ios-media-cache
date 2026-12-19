import AVFoundation
import Foundation
import Network
import UIKit


// Ranking and sizes mirror Android's VideoPlayerPool (adapted there from Media3 1.9.0
// `DefaultPreloadManager`, Apache-2.0, notice kept on Android): the same four ranks in the same
// order. Case names follow Swift lowerCamelCase (intended difference).

/// Who a pooled player is held for, highest first. Each hold keeps its rank; a rank's stage
/// (`isStage1`) decides whose player a decoder-busy video may take: a Stage-2 video never takes a
/// story page's player.
public enum PoolPriority: Int, Sendable, Comparable {
    /// The story viewer's page on screen (Stage 1).
    case viewerPage = 0
    /// On screen and wants to play now (a floater, PIP, a canvas or nudge video, a carousel
    /// slide, a rail card). Stage 2.
    case onScreen = 1
    case viewerNext = 2
    case viewerPrev = 3

    public static func < (lhs: PoolPriority, rhs: PoolPriority) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The story viewer's own pages: the one on screen and the neighbours the plan keeps ready.
    /// Never taken by a Stage-2 video. Everything else is Stage 2.
    public var isStage1: Bool { self == .viewerPage || self == .viewerNext || self == .viewerPrev }
}

/// Coarse device bucket; only the pool size reads it.
public enum DeviceClass: Sendable, Equatable {
    case low
    case mid
    case high
}

/// Pool sizes per device class (Decided, OD-1). TODO(measure #157): placeholders until story
/// playback is profiled on low, mid and high devices.
public func maxPoolPlayers(deviceClass: DeviceClass) -> Int {
    switch deviceClass {
    case .low: 2
    case .mid: 3
    case .high: 4
    }
}

/// Classifies `ProcessInfo.physicalMemory`; thresholds are heuristics. Unknown (0) is the middle.
public func deviceClassFor(physicalMemoryBytes: UInt64) -> DeviceClass {
    let gib: UInt64 = 1_024 * 1_024 * 1_024
    switch physicalMemoryBytes {
    case 0: return .mid
    case ..<(4 * gib): return .low
    case ..<(7 * gib): return .mid
    default: return .high
    }
}

/// The process-wide video players, leased by key (T4).
///
/// - The same key and URL hands over the same player with no new item, so the frame survives.
/// - Every `borrow` is one hold, taken when the surface mounts, and is paired with one
///   `giveBack`; the player is freed when the last hold lets go. Whether a borrow shares another
///   one's player is never decided up front (N6).
/// - A freed player is paused and kept with its item: a remount under the same key and URL gets
///   it back where it was (rotation, swipe back; N2). A finished showing, or the same file under
///   another key, restarts at 0. After `parkSeconds` free it lets go of its item, so the range
///   cache stops downloading a file nobody shows (the same when the app enters the background); a
///   later borrow gets a new item and the surface resumes at the old playhead (`takeResumeMs`).
/// - Each hold carries its own rank; a key ranks as the highest of its current holds, so its
///   rank drops when a higher hold goes (OD-10, R2-06a).
/// - A borrow of a held key with another URL re-points the player and tells every other holder
///   through its eviction observer: their holds end, they show their still and borrow again
///   when they next open (OD-10, R2-06c; no silent re-point, N5).
/// - Every player comes from the pool (OD-15): a `MediaVideo` with no natural key borrows under
///   a key of its own and `discard`s it when it leaves, so nothing is left idle for a dead node.
/// - A player whose item failed gets a new item on its next borrow: a borrow never inherits a
///   failure.
/// - No live-player ceiling (decoder-driven capacity, 2026-11-13): every borrow gets a player. Up
///   to `maxPlayers` are pooled; above that a borrow gets an extra player. Capacity is met only
///   when a player fails because no decoder is free (`VideoFailure.decoderBusy`): its showing
///   calls `replaceForDecoderBusy`, which takes another holder's player that can hold a decoder
///   (not one with no item or a failed one): ready and paused first, then ready and playing, then
///   still opening; the least recently borrowed within each. Never the borrower's own key, never a
///   story page's (Stage 1, `PoolPriority.isStage1`) for a Stage-2 borrower, and the visible
///   page's (`viewerPage`) only for the newly visible page, as the page being left, last. The
///   holder taken is told and shows its still; its playhead is kept so it resumes there when it
///   is shown again (`takeResumeMs`, decision 2a). Nobody takes a player back automatically.
/// - An extra given back is parked, not destroyed, so a borrow in the next seconds reuses it;
///   after `parkSeconds` it is destroyed while the pool is over its size. A memory warning
///   (`onMemoryPressure`) destroys idle players and the holds of story pages not on screen. Entering the
///   background (`onBackground`) only lets free players go of their items, keeping the players and
///   every hold, so a user who switches apps for a moment comes back to warm players.
/// - Bookkeeping is bounded by the live players (N8), plus eviction observers and at most
///   `keptPlayheadLimit` playheads of taken keys.
/// - One Digia video makes sound at a time: `sound` says which. The shared audio session follows
///   it (`SoundSession`): a default session becomes `.ambient` at the first borrow, `.playback`
///   while a video is audible, and the host's own category again after.
///
/// All calls run on the main thread.
public final class VideoPlayerPool: @unchecked Sendable {
    private struct Holder {
        var url: URL
        let player: DigiaVideoPlayer
        var seq: UInt64
        /// Which incarnation of the key's hold this is: new for every holder created and for every
        /// re-point (the other holders' holds end then), so a late give-back can tell it is stale.
        var epoch: UInt64 = 0
        /// One rank per current hold.
        var holds: [PoolPriority]
        /// Where the player resumes after its idle item was let go; taken once by `takeResumeMs`.
        var resumeMs: Int64? = nil
        /// Where the key's last player was when a replacement took it (decision 2a); taken once by
        /// `takeKeptMs`. Kept apart from `resumeMs`: a taken playhead beats the surface's own start.
        var keptMs: Int64? = nil
        /// The highest rank among the current holds.
        /// No hold: a Stage-2 rank, so it never counts as a story page.
        var priority: PoolPriority { holds.min() ?? .onScreen }
    }

    private struct FreePlayer {
        let player: DigiaVideoPlayer
        let key: String
        let url: URL
        /// It was at its end when given back: a revisit restarts.
        let finished: Bool
        /// When it was given back while the pool was over its size; nil when it is within it.
        var parkedAt: TimeInterval?
        /// When it was given back.
        let freedAt: TimeInterval
        /// Its playhead when its item was let go; nil while it keeps its item.
        var resumeMs: Int64? = nil
    }

    /// A showing this close to its end counts as finished, as on Android.
    public static let finishedWithin: TimeInterval = 0.5

    /// How long an extra player given back is kept for reuse before it is destroyed (OD-24), and
    /// how long any player given back keeps its item before letting it go.
    public static let parkSeconds: TimeInterval = 8

    /// The most playheads of taken keys kept at once, the oldest dropped first (N8).
    public static let keptPlayheadLimit = 8

    public let maxPlayers: Int
    /// Which video makes sound (at most one). The showings claim and release it.
    public let sound: SoundOwner
    /// Which video plays (Scenario 3B): the latest to start; the ones below it pause and resume.
    public let playback = PlaybackOwner()
    let soundSession: SoundSession
    /// Called on every `replaceForDecoderBusy`, with the players alive at that moment (held and
    /// free) and whether another holder's player was taken; the SDK reports it as health.
    public var onDecoderBusy: (@MainActor (_ livePlayers: Int, _ replaced: Bool) -> Void)?
    private let clock: () -> TimeInterval
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var trimScheduled = false
    private let makeItem: @MainActor (URL) -> AVPlayerItem
    private let releaseItem: @MainActor (AVPlayerItem) -> Void
    /// Builds the engine player around one native player; they live and die together (D2).
    private let makePlayer: @MainActor (AVPlayerItem) -> DigiaVideoPlayer
    /// The engine's debug lines; the host SDK routes them to its own logger.
    private let log: @MainActor (String) -> Void
    private var holders: [String: Holder] = [:]
    private var free: [FreePlayer] = []
    private var evictionObservers: [String: [UUID: @MainActor () -> Void]] = [:]
    /// The playhead of a key whose player a decoder-busy replacement took (decision 2a), for that
    /// key's next borrow of the same URL. Dropped at that key's next borrow. At most
    /// `keptPlayheadLimit` entries, the oldest dropped first (N8).
    private var evictedResume: [String: (url: URL, ms: Int64, at: UInt64)] = [:]
    private var seq: UInt64 = 0
    /// The session negative cache (P2): links that failed with an HTTP 4xx (not 408, 429 or 416) or as an
    /// invalid URL, by the full trimmed URL string, for the life of the pool. Only an opted-in reader consults it.
    private var knownFailures: [String: VideoShowingFailure] = [:]
    /// Tokens from `observeMemoryPressure`, removed in `deinit`.
    private var memoryPressureObservers: [NSObjectProtocol] = []
    /// What to run when the network comes back (`whenNetworkReturns`), each once.
    private var networkReturnHandlers: [UUID: @MainActor () -> Void] = [:]
    /// Started with the first `whenNetworkReturns`; cancelled in `deinit`.
    private var pathMonitor: NWPathMonitor?
    private var pathSatisfied = true

    public init(
        maxPlayers: Int = maxPoolPlayers(deviceClass: deviceClassFor(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)),
        onDecoderBusy: (@MainActor (_ livePlayers: Int, _ replaced: Bool) -> Void)? = nil,
        clock: @escaping () -> TimeInterval = { MonotonicClock.nowSeconds() },
        schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, task in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { task() } }
        },
        makeItem: @escaping @MainActor (URL) -> AVPlayerItem,
        releaseItem: @escaping @MainActor (AVPlayerItem) -> Void = { item in
            // An item that reads through the range cache stops its requests there.
            ((item.asset as? AVURLAsset)?.resourceLoader.delegate as? MediaResourceLoader)?.cancelLoading(for: item)
        },
        makePlayer: @escaping @MainActor (AVPlayerItem) -> DigiaVideoPlayer = { DigiaVideoPlayer(player: AVPlayer(playerItem: $0)) },
        log: @escaping @MainActor (String) -> Void = { _ in },
        soundSessionPort: SoundSessionPort? = nil
    ) {
        self.maxPlayers = max(1, maxPlayers)
        let session = SoundSession(port: soundSessionPort)
        soundSession = session
        sound = SoundOwner(onOwnerChanged: { session.ownerChanged(hasOwner: $0) })
        self.onDecoderBusy = onDecoderBusy
        self.clock = clock
        self.schedule = schedule
        self.makeItem = makeItem
        self.releaseItem = releaseItem
        self.makePlayer = makePlayer
        self.log = log
    }

    /// One hold on the player for `key`. Never refused: there is no live-player ceiling.
    @MainActor
    public func borrow(key: String, url: URL, priority: PoolPriority) -> DigiaVideoPlayer {
        soundSession.prepare()
        seq &+= 1
        if var existing = holders[key] {
            let repointed = existing.url != url
            // A failed item never recovers: a borrow never inherits a failure, it retries.
            if repointed || Self.hasFailed(existing.player) {
                existing.url = url
                existing.resumeMs = nil
                existing.keptMs = nil
                replaceItem(of: existing.player.avPlayer, with: makeItem(url))
            }
            if repointed {
                // The other holders' URL is gone: their holds end and they are told (R2-06c).
                existing.holds = []
            }
            if repointed { existing.epoch = nextEpoch() }
            existing.seq = seq
            existing.holds.append(priority)
            holders[key] = existing
            VideoEngineDebug.log("pool borrow key=\(key) rank=\(priority) held player\(repointed ? " repointed to \(VideoEngineDebug.describe(url))" : "") holds=\(existing.holds.count)")
            if repointed { notifyEvicted(key) }
            return existing.player
        }
        // Where a replacement left this key's last player (decision 2a); the surface's own start
        // still wins over it (OD-22).
        let evictedMs = evictedResume.removeValue(forKey: key).flatMap { $0.url == url ? $0.ms : nil }
        // Prefer the free player that last played this key and URL, so it resumes.
        let match = free.lastIndex { $0.key == key && $0.url == url } ?? (free.isEmpty ? nil : free.count - 1)
        if let match {
            let reused = free.remove(at: match)
            var resumeMs: Int64?
            if reused.url != url || reused.player.avPlayer.currentItem == nil || Self.hasFailed(reused.player) {
                replaceItem(of: reused.player.avPlayer, with: makeItem(url))
                // Its idle item was let go: the new one resumes where the old one was.
                if reused.url == url, reused.key == key, !reused.finished { resumeMs = reused.resumeMs }
            } else if reused.key != key || reused.finished {
                // Same file under another key (two rail cards), or a finished showing: restart.
                reused.player.avPlayer.seek(to: .zero)
            }
            // Otherwise the same key and URL: it resumes where it was (N2).
            holders[key] = Holder(url: url, player: reused.player, seq: seq, epoch: nextEpoch(), holds: [priority], resumeMs: resumeMs, keptMs: evictedMs)
            VideoEngineDebug.log("pool borrow key=\(key) rank=\(priority) reused free player of \(reused.key) url=\(VideoEngineDebug.describe(url))")
            return reused.player
        }
        let player = makePlayer(makeItem(url))
        holders[key] = Holder(url: url, player: player, seq: seq, epoch: nextEpoch(), holds: [priority], keptMs: evictedMs)
        VideoEngineDebug.log("pool borrow key=\(key) rank=\(priority) new player url=\(VideoEngineDebug.describe(url)) live=\(livePlayerCount)")
        return player
    }

    /// Like `borrow`, for a caller that opts in to the session negative cache: a link that failed
    /// with a remembered failure (`recordFailure`) is refused at once with that failure,
    /// with no player handed out and no load started. Any other link borrows exactly as `borrow`
    /// does, so a 5xx, network or decode failure is retried.
    @MainActor
    public func borrowUnlessKnownFailed(
        key: String, url: URL, priority: PoolPriority
    ) -> Result<DigiaVideoPlayer, VideoShowingFailure> {
        if let known = recordedFailure(for: url) {
            VideoEngineDebug.log("pool borrow key=\(key) refused: known failure \(known) url=\(VideoEngineDebug.describe(url))")
            return .failure(known)
        }
        return .success(borrow(key: key, url: url, priority: priority))
    }

    /// Remembers that `url` failed, for the readers that opt in (`recordedFailure`,
    /// `borrowUnlessKnownFailed`). Only an HTTP 4xx and an invalid URL are kept, except 408, 429 and
    /// 416: those, a 5xx, a network or a decode failure may pass, so the link is tried again. Keyed by
    /// the full trimmed URL string, so a re-signed link is a new link while the identical one is
    /// refused at once (P1r1-01). Every surface records; nothing here
    /// changes what a borrow does.
    @MainActor
    public func recordFailure(_ failure: VideoShowingFailure, for url: URL) {
        let remembered: Bool
        switch failure {
        case .invalidURL: remembered = true
        case let .player(.http(status)): remembered = (400..<500).contains(status) && ![408, 429, 416].contains(status)
        case .player: remembered = false
        }
        guard remembered else { return }
        knownFailures[url.absoluteString] = failure
        VideoEngineDebug.log("pool negative cache: \(failure) url=\(VideoEngineDebug.describe(url))")
    }

    /// The failure recorded for exactly `url`, if any. Nil for a link that never failed or failed in
    /// a way that is not remembered.
    @MainActor
    public func recordedFailure(for url: URL) -> VideoShowingFailure? {
        knownFailures[url.absoluteString]
    }

    /// Releases one hold of `priority` on `key` while it is still `player`'s. A stale call
    /// (evicted, re-pointed away, released, re-borrowed by another player) is a no-op. The key's
    /// rank becomes the highest of the holds left. The last hold pauses the player and keeps it,
    /// or destroys it while the pool is over its size.
    @MainActor
    public func giveBack(key: String, player: DigiaVideoPlayer, priority: PoolPriority) {
        guard var holder = holders[key], holder.player === player,
              let index = holder.holds.firstIndex(of: priority) else { return }
        holder.holds.remove(at: index)
        guard holder.holds.isEmpty else {
            holders[key] = holder
            return
        }
        holders[key] = nil
        player.pause()
        // Nobody holds it now: no holder that gave it back gets the next holder's events.
        player.removeAllObservers()
        let now = clock()
        let parked = holders.count + free.count >= maxPlayers
        free.append(FreePlayer(
            player: player, key: key, url: holder.url, finished: Self.isFinished(player.avPlayer),
            parkedAt: parked ? now : nil, freedAt: now))
        VideoEngineDebug.log("pool giveBack key=\(key) \(parked ? "parked (over size)" : "kept idle") live=\(livePlayerCount)")
        scheduleTrim(after: Self.parkSeconds)
    }

    /// Moves one hold of `oldPriority` on `key` to `newPriority`, keeping the same player: nothing
    /// is reopened, the item keeps playing and its playhead is untouched. A stale call (evicted,
    /// re-pointed away, re-borrowed by another player, no hold of `oldPriority` left) does nothing
    /// and answers false. A hold that moves up counts as the latest borrow, as a new borrow at that
    /// rank would (it is then the visible page `onMemoryPressure` looks for); one that moves down
    /// keeps its recency.
    @MainActor
    @discardableResult
    public func reRank(key: String, player: DigiaVideoPlayer, from oldPriority: PoolPriority, to newPriority: PoolPriority) -> Bool {
        guard oldPriority != newPriority,
              var holder = holders[key], holder.player === player,
              let index = holder.holds.firstIndex(of: oldPriority) else { return false }
        holder.holds[index] = newPriority
        if newPriority < oldPriority {
            seq &+= 1
            holder.seq = seq
        }
        holders[key] = holder
        VideoEngineDebug.log("pool reRank key=\(key) \(oldPriority) -> \(newPriority)")
        return true
    }

    /// `key`'s player failed because no decoder is free (`VideoFailure.decoderBusy`). With
    /// `replace`, takes another holder's player to free its decoder, in `decoderBusyVictim`'s
    /// order. The holder taken is told (its eviction observers) and its playhead kept. `key`'s player then gets a new item of its
    /// URL and is returned. Nil when `replace` is false, `key` is not held, or there is nothing to
    /// take: the caller shows its still and gives its hold back. Reported through `onDecoderBusy`.
    @MainActor
    public func replaceForDecoderBusy(key: String, priority: PoolPriority, replace: Bool = true) -> DigiaVideoPlayer? {
        let victim = replace && holders[key] != nil ? decoderBusyVictim(for: key, priority: priority) : nil
        reportDecoderBusy(replaced: victim != nil)
        if victim == nil { VideoEngineDebug.log("pool decoder busy: key=\(key) shows its still (nothing to take)") }
        guard let victim, let taken = holders.removeValue(forKey: victim), var holder = holders[key] else { return nil }
        take(taken, of: victim)
        log("Video player taken for a decoder-busy video (key=\(key), from=\(victim))")
        VideoEngineDebug.log("pool decoder busy: key=\(key) took the player of \(victim)")
        replaceItem(of: holder.player.avPlayer, with: makeItem(holder.url))
        seq &+= 1
        holder.seq = seq
        holders[key] = holder
        notifyEvicted(victim)
        return holder.player
    }

    /// Reports a decoder-busy failure that did not go through `replaceForDecoderBusy` (the OS
    /// reclaiming a decoder the item was already playing on, or a second busy in one grant).
    @MainActor
    public func reportDecoderBusy(replaced: Bool) {
        onDecoderBusy?(livePlayerCount, replaced)
    }

    /// Where `key`'s player was when a replacement took it, in ms, once it is borrowed again;
    /// nil otherwise. Taken once.
    @MainActor
    public func takeKeptMs(for key: String, player: DigiaVideoPlayer) -> Int64? {
        guard var holder = holders[key], holder.player === player, let keptMs = holder.keptMs else { return nil }
        holder.keptMs = nil
        holders[key] = holder
        return keptMs
    }

    /// Where `key`'s player should start because its idle item was let go and a new one made, in
    /// ms; nil otherwise. Taken once: the first surface to open the player resumes it.
    @MainActor
    public func takeResumeMs(for key: String, player: DigiaVideoPlayer) -> Int64? {
        guard var holder = holders[key], holder.player === player, let resumeMs = holder.resumeMs else { return nil }
        holder.resumeMs = nil
        holders[key] = holder
        return resumeMs
    }

    /// Ends the hold of a node whose key nobody else can borrow (OD-15): the player is destroyed,
    /// not kept idle. A stale call (evicted, re-pointed away, re-borrowed by another player) is a
    /// no-op.
    @MainActor
    public func discard(key: String, player: DigiaVideoPlayer) {
        guard let holder = holders[key], holder.player === player else { return }
        holders[key] = nil
        destroy(player)
        VideoEngineDebug.log("pool discard key=\(key)")
    }

    /// Calls `handler` if `key`'s player is evicted while the observer is registered.
    @MainActor
    public func observeEviction(of key: String, _ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        evictionObservers[key, default: [:]][id] = handler
        return id
    }

    @MainActor
    public func removeEvictionObserver(_ id: UUID, for key: String) {
        evictionObservers[key]?[id] = nil
        if evictionObservers[key]?.isEmpty == true { evictionObservers[key] = nil }
    }

    /// Memory pressure (OD-24): destroys every free and parked player, and takes back the players
    /// held only for story pages that are not on screen: the neighbours the plan keeps ready, and
    /// the page just left, which keeps its visible-page rank until the new page's first frame. The
    /// page on screen is the most recently borrowed holder with a `viewerPage` hold. A page taken
    /// back gets a new player when it is shown again, and starts over (a story page always does).
    /// Players anything else holds stay. The SDK calls it on a memory warning; entering the
    /// background is `onBackground`.
    @MainActor
    public func onMemoryPressure() {
        let idle = free
        free.removeAll()
        idle.forEach { destroy($0.player) }
        let current = holders.filter { $0.value.holds.contains(.viewerPage) }.max { $0.value.seq < $1.value.seq }?.key
        let offScreenPages = holders.filter {
            $0.key != current && !$0.value.holds.isEmpty && $0.value.holds.allSatisfy(\.isStage1)
        }
        for key in offScreenPages.keys { evict(key: key) }
        VideoEngineDebug.log("pool memory pressure: destroyed \(idle.count) free, evicted \(offScreenPages.count) off-screen story pages")
    }

    /// The app entered the background: every free player lets go of its item, keeping its playhead
    /// as `trimParked` does for an idle one, so the decoder is freed and the range cache stops
    /// downloading a file nobody can see. The players themselves stay, and so does every hold
    /// (the story's previous page too): a borrow after the app returns gets the same player with a
    /// new item that resumes at the playhead (`takeResumeMs`). Held players are the showings' to
    /// pause (`VideoShowing.setAppActive`). A memory warning is `onMemoryPressure`.
    @MainActor
    public func onBackground() {
        for index in free.indices { letGoOfItem(at: index) }
        VideoEngineDebug.log("pool background: \(free.count) free players let go of their items")
    }

    /// Destroys parked players while the pool is over its size, oldest first, once each has been
    /// parked `parkSeconds`. Then every player free for `parkSeconds` lets go of its item, keeping
    /// its playhead: an idle item keeps downloading its file through the range cache, and keeps a
    /// decoder. A younger one schedules the next pass. Never touches held players.
    @MainActor
    public func trimParked() {
        trimScheduled = false
        let now = clock()
        var nextIn: TimeInterval?
        while holders.count + free.count > maxPlayers {
            guard let oldest = free.indices.min(by: { (free[$0].parkedAt ?? -.infinity) < (free[$1].parkedAt ?? -.infinity) })
            else { break }
            if let since = free[oldest].parkedAt, now - since < Self.parkSeconds {
                nextIn = Self.parkSeconds - (now - since)
                break
            }
            let destroyed = free.remove(at: oldest)
            destroy(destroyed.player)
            VideoEngineDebug.log("pool trim: destroyed parked player of \(destroyed.key)")
        }
        for index in free.indices {
            guard free[index].player.avPlayer.currentItem != nil else { continue }
            let idle = now - free[index].freedAt
            guard idle >= Self.parkSeconds else {
                nextIn = min(nextIn ?? .infinity, Self.parkSeconds - idle)
                continue
            }
            letGoOfItem(at: index)
            VideoEngineDebug.log("pool trim: idle player of \(free[index].key) let go of its item (idle stop)")
        }
        if let nextIn { scheduleTrim(after: nextIn) }
    }

    /// Destroys every player, held or free. Later give-backs are no-ops. Nobody owns the sound
    /// after it, so the audio session goes back to the host's.
    @MainActor
    public func release() {
        holders.values.forEach { destroy($0.player) }
        free.forEach { destroy($0.player) }
        holders.removeAll()
        free.removeAll()
        evictedResume.removeAll()
        sound.releaseAll()
        playback.releaseAll()
        VideoEngineDebug.log("pool release: every player destroyed")
    }

    // MARK: - Debug

    /// The pool as it is now, for a debug screen. Main thread.
    @MainActor
    public func debugSnapshot() -> VideoPoolDebugSnapshot {
        let ownerPlayer = sound.currentOwner.flatMap(VideoShowing.debugPlayer(of:))
        var players: [VideoPoolDebugSnapshot.Player] = []
        func row(_ key: String, _ url: URL, _ player: DigiaVideoPlayer, _ ranks: [PoolPriority],
                 _ state: VideoPoolDebugSnapshot.Player.State) -> VideoPoolDebugSnapshot.Player {
            VideoPoolDebugSnapshot.Player(
                index: players.count, key: key, url: url.absoluteString,
                ranks: ranks.sorted().map { "\($0)" }, state: state,
                playing: player.avPlayer.currentItem != nil && player.isPlaying,
                muted: player.avPlayer.isMuted, positionMs: player.positionMs, durationMs: player.durationMs,
                ownsSound: ownerPlayer != nil && ownerPlayer === player)
        }
        for (key, holder) in holders.sorted(by: { $0.value.seq > $1.value.seq }) {
            players.append(row(key, holder.url, holder.player, holder.holds, .held))
        }
        for entry in free.reversed() {
            let state: VideoPoolDebugSnapshot.Player.State =
                entry.player.avPlayer.currentItem == nil ? .idleStopped : (entry.parkedAt != nil ? .parked : .idle)
            players.append(row(entry.key, entry.url, entry.player, [], state))
        }
        let ownerInPool = ownerPlayer.map { owner in
            holders.values.contains { $0.player === owner } || free.contains { $0.player === owner }
        } ?? true
        return VideoPoolDebugSnapshot(
            maxPlayers: maxPlayers, players: players,
            soundReason: sound.heldReason.map { "\($0)" }, soundOwnerOutsidePool: !ownerInPool)
    }

    /// Takes back every player: held ones are evicted (their surfaces are told and show their
    /// still), free ones destroyed. A debug action; the SDK itself never evicts everything.
    @MainActor
    public func debugEvictAll() {
        let idle = free
        free.removeAll()
        idle.forEach { destroy($0.player) }
        let held = Array(holders.keys)
        for key in held { evict(key: key) }
        VideoEngineDebug.log("pool debug evict all: \(held.count) held, \(idle.count) free")
    }

    deinit {
        for observer in memoryPressureObservers { NotificationCenter.default.removeObserver(observer) }
        pathMonitor?.cancel()
    }

    // MARK: - Network

    /// Runs `handler` once, the next time the device's network comes back (its path turns
    /// satisfied after it was not). A showing that failed for the network uses it to try again.
    @MainActor
    func whenNetworkReturns(_ handler: @escaping @MainActor () -> Void) -> UUID {
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let satisfied = path.status == .satisfied
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.pathChanged(satisfied: satisfied) } }
            }
            monitor.start(queue: DispatchQueue(label: "tech.digia.engage.video-network", qos: .utility))
            pathMonitor = monitor
        }
        let id = UUID()
        networkReturnHandlers[id] = handler
        return id
    }

    @MainActor
    func cancelNetworkReturn(_ id: UUID) {
        networkReturnHandlers[id] = nil
    }

    @MainActor
    private func pathChanged(satisfied: Bool) {
        defer { pathSatisfied = satisfied }
        if satisfied, !pathSatisfied { networkReturned() }
    }

    /// The network came back: every waiting handler runs, once. Internal for a test.
    @MainActor
    func networkReturned() {
        let handlers = networkReturnHandlers
        networkReturnHandlers.removeAll()
        VideoEngineDebug.log("pool network returned: \(handlers.count) failed videos try again")
        handlers.values.forEach { $0() }
    }

    /// The player `key` holds, if any. The story rail hands it to the viewer.
    @MainActor public func heldPlayer(for key: String) -> DigiaVideoPlayer? { holders[key]?.player }

    private var epochCounter: UInt64 = 0
    private func nextEpoch() -> UInt64 {
        epochCounter &+= 1
        return epochCounter
    }

    /// The incarnation of `key`'s hold now (see `Holder.epoch`); nil when the key is not held.
    @MainActor func holdEpoch(for key: String) -> UInt64? { holders[key]?.epoch }

    // MARK: - Test seams

    @MainActor var heldKeys: Set<String> { Set(holders.keys) }
    @MainActor var livePlayerCount: Int { holders.count + free.count }
    @MainActor func priority(of key: String) -> PoolPriority? { holders[key]?.priority }
    /// Every bookkeeping entry; bounded by the live players and the mounted surfaces (N8).
    @MainActor var bookkeepingCount: Int {
        holders.count + free.count + evictionObservers.values.reduce(0) { $0 + $1.count } + evictedResume.count
            + networkReturnHandlers.count
    }

    /// Playheads kept for keys a replacement took (decision 2a).
    @MainActor var keptPlayheadCount: Int { evictedResume.count }

    // MARK: - Private

    @MainActor
    private func scheduleTrim(after delay: TimeInterval) {
        guard !trimScheduled else { return }
        trimScheduled = true
        schedule(delay) { [weak self] in self?.trimParked() }
    }

    /// The holder a decoder-busy `key` takes. Only a holder that can hold a decoder counts: one with
    /// no item or a failed item frees nothing, so it is never taken. Order: ready and paused, ready
    /// and playing, then not yet ready (still opening, last resort); least recently borrowed within
    /// each. Never `key`; no holder with any Stage-1 hold for a Stage-2 borrower; a holder with a
    /// visible story page's hold (`viewerPage`) only for a `viewerPage` borrower, and after every
    /// other holder: only one page is visible, so the other is the page being left, whose hold
    /// lasts until the new page's first frame (G-05).
    @MainActor
    private func decoderBusyVictim(for key: String, priority: PoolPriority) -> String? {
        holders.filter { entry in
            let holds = entry.value.holds
            guard entry.key != key, let status = entry.value.player.avPlayer.currentItem?.status, status != .failed
            else { return false }
            if holds.contains(.viewerPage), priority != .viewerPage { return false }
            return priority.isStage1 || holds.allSatisfy { !$0.isStage1 }
        }
        .min { Self.victimRank($0.value) < Self.victimRank($1.value) }?
        .key
    }

    /// `decoderBusyVictim`'s order: the page being left last, then not ready after ready, then
    /// playing after paused, then the least recently borrowed.
    private static func victimRank(_ holder: Holder) -> (Int, Int, Int, UInt64) {
        let avPlayer = holder.player.avPlayer
        return (
            holder.holds.contains(.viewerPage) ? 1 : 0,
            avPlayer.currentItem?.status == .readyToPlay ? 0 : 1,
            // A stalled player (waiting for data) is still playing: it is not the cheap victim.
            avPlayer.timeControlStatus == .paused ? 0 : 1,
            holder.seq
        )
    }

    /// A free player lets go of its item and keeps its playhead for the next borrow of its key
    /// and URL (`resumeMs`), which gets a new item. The player stays.
    @MainActor
    private func letGoOfItem(at index: Int) {
        guard let item = free[index].player.avPlayer.currentItem else { return }
        let playhead = item.currentTime()
        if playhead.isNumeric, playhead.seconds > 0 {
            free[index].resumeMs = Int64(playhead.seconds * 1_000)
        }
        replaceItem(of: free[index].player.avPlayer, with: nil)
    }

    /// Memory pressure's eviction: keeps no playhead, since a story page always restarts (owner,
    /// R4-02); a kept entry would only push a taken video's out of the capped map.
    @MainActor
    private func evict(key: String) {
        guard let holder = holders.removeValue(forKey: key) else { return }
        evictedResume[key] = nil
        destroy(holder.player)
        notifyEvicted(key)
    }

    /// Destroys a holder's player the pool takes back, keeping its playhead for the key's next
    /// borrow of the same URL (decision 2a). A finished showing keeps nothing: it restarts.
    @MainActor
    private func take(_ holder: Holder, of key: String) {
        let playhead = holder.player.avPlayer.currentTime()
        if !Self.isFinished(holder.player.avPlayer), playhead.isNumeric, playhead.seconds > 0 {
            seq &+= 1
            evictedResume[key] = (holder.url, Int64(playhead.seconds * 1_000), seq)
            if evictedResume.count > Self.keptPlayheadLimit, let oldest = evictedResume.min(by: { $0.value.at < $1.value.at })?.key {
                evictedResume[oldest] = nil
            }
        } else {
            evictedResume[key] = nil
        }
        destroy(holder.player)
    }

    @MainActor
    private func notifyEvicted(_ key: String) {
        evictionObservers[key]?.values.forEach { $0() }
    }

    @MainActor
    private func destroy(_ player: DigiaVideoPlayer) {
        player.avPlayer.pause()
        replaceItem(of: player.avPlayer, with: nil)
        player.release()
    }

    /// Every item the pool drops or replaces is handed to `releaseItem` first: AVFoundation never
    /// cancels the requests of an item it lets go, so the range cache would keep downloading it.
    @MainActor
    private func replaceItem(of player: AVPlayer, with item: AVPlayerItem?) {
        if let old = player.currentItem { releaseItem(old) }
        player.replaceCurrentItem(with: item)
    }

    /// Whether the player's item cannot recover: it failed, or the player told it failed for an
    /// unreachable origin (`DigiaVideoPlayer.offlineFailed`). A borrow replaces it.
    @MainActor
    private static func hasFailed(_ player: DigiaVideoPlayer) -> Bool {
        player.avPlayer.currentItem?.status == .failed || player.offlineFailed
    }

    /// Whether the player is at the end of its item (within `finishedWithin`).
    public static func isFinished(_ player: AVPlayer) -> Bool {
        guard let item = player.currentItem, item.duration.isNumeric else { return false }
        return item.currentTime().seconds >= item.duration.seconds - finishedWithin
    }
}

extension VideoPlayerPool {
    /// Opt-in (OD-24): a memory warning calls `onMemoryPressure`, and the app entering the
    /// background calls `onBackground`. Observed for the process, so call it once for a pool that
    /// lives as long as the process. The observers hold the pool weakly.
    public func observeMemoryPressure() {
        memoryPressureObservers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onMemoryPressure() }
        })
        memoryPressureObservers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onBackground() }
        })
    }
}
