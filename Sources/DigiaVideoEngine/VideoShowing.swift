import AVFoundation
import Combine
import Foundation

/// What a `VideoShowing` shows: the inputs a video view passes on every update.
public struct VideoShowingSpec: Equatable {
    public var url: String
    /// The pool key. Nil borrows under a key of the showing's own and discards its player when it
    /// leaves (OD-15).
    public var key: String?
    public var priority: PoolPriority
    public var loop: Bool
    public var muted: Bool
    /// The level when not muted, 0...1. Independent of `muted`.
    public var volume: Float
    /// Autoplay, or the surface's own play state (the story page, the rail card).
    public var autoplay: Bool
    /// Whether a refused or evicted Stage-2 borrow waits in the pool's queue. The story rail and
    /// the floater pass false: they give up (`onGiveUp`).
    public var waitsForPlayer: Bool
    /// Where an opened player is put; nil keeps the pool's playhead, so a remount resumes.
    public var startMs: Int64?
    /// Whether something better than a spinner shows before the first frame (a usable still, or a
    /// bare view whose caller draws its own). Only when not does the spinner come.
    public var hasStill: Bool

    public init(
        url: String, key: String? = nil, priority: PoolPriority = .onScreen, loop: Bool = false,
        muted: Bool = true, volume: Float = 1, autoplay: Bool = true, waitsForPlayer: Bool = true,
        startMs: Int64? = nil, hasStill: Bool = false
    ) {
        self.url = url
        self.key = key
        self.priority = priority
        self.loop = loop
        self.muted = muted
        self.volume = volume
        self.autoplay = autoplay
        self.waitsForPlayer = waitsForPlayer
        self.startMs = startMs
        self.hasStill = hasStill
    }
}

/// Why a showing failed. Each SDK maps it to its own health cause.
public enum VideoShowingFailure: Equatable, Sendable {
    /// The URL is not usable; nothing was borrowed.
    case invalidURL
    case player(VideoFailure)
}

/// Where a showing is, the same five cases on every engine. `playing` and `paused` follow the
/// player's rate.
public enum VideoShowingState: Equatable {
    /// In the pool's queue, on its still.
    case waiting
    /// Borrowing, or given up, with no player.
    case pending
    case playing(DigiaVideoPlayer)
    case paused(DigiaVideoPlayer)
    case failed(VideoShowingFailure)

    public static func == (lhs: VideoShowingState, rhs: VideoShowingState) -> Bool {
        switch (lhs, rhs) {
        case (.waiting, .waiting), (.pending, .pending): return true
        case let (.playing(a), .playing(b)), let (.paused(a), .paused(b)): return a === b
        case let (.failed(a), .failed(b)): return a == b
        default: return false
        }
    }
}

/// One video on screen, headless: everything a video view decides, so the view only draws
/// (phase 3, `shared-video-showing-plan.md`). The rules, the same on every engine:
///
/// 1. `show` borrows under the key and rank; an unusable URL fails at once, with no borrow.
/// 2. A refused borrow is tried once more after the frame is applied (`frameApplied`; on iOS the
///    next main-queue turn, which the showing posts itself): a surface taking over from one that
///    leaves in the same turn asks before the leaving one gave its player back. Refused again, a
///    Stage-2 showing that `waitsForPlayer` waits in the pool's queue on its still; any other
///    gives up (`onGiveUp`). A woken waiter refused again keeps its place.
/// 3. Wants to play: autoplay or the user (`setPlaying`, or a play or pause from the native
///    controls, heard on the player's rate). The end of the video is not a pause. It orders the
///    queue (`updateWait`), and a waiting still asked to play tries to borrow at once.
/// 4. Eviction (the pool's eviction observer, R2-06c and OD-24): the still shows again and the
///    showing waits, or gives up. On wake it borrows again; the pool hands back the kept playhead
///    (`takeResumeMs`, decision 2a).
/// 5. Start: `startMs` wins over the pool's playhead; the player starts once that seek lands.
/// 6. Failure: the player goes back at once, so a waiter starts; `onFailure` once per opened URL.
/// 7. `close` cancels the wait and gives back the hold (or discards a player of its own key).
/// 8. `setAppActive(false)` pauses what was playing; `true` resumes only that.
/// 9. `showSpinner` after `spinnerDelay` with no first frame, only without a still.
///
/// Main actor only.
@MainActor
public final class VideoShowing: ObservableObject, DigiaVideoPlayerObserver {
    @Published public private(set) var player: DigiaVideoPlayer?
    @Published public private(set) var firstFrameShown = false
    @Published public private(set) var failure: VideoShowingFailure?
    @Published public private(set) var showSpinner = false
    @Published public private(set) var state: VideoShowingState = .pending

    /// Once per opened URL and holder, at the view's first frame (`frameShown`).
    public var onFirstFrame: (() -> Void)?
    /// The player at its first frame (the story reads its playhead).
    public var onReady: ((DigiaVideoPlayer) -> Void)?
    /// Played to the end without looping.
    public var onEnded: (() -> Void)?
    public var onFailure: ((VideoShowingFailure) -> Void)?
    /// No player for a showing that does not wait (refused twice, or evicted).
    public var onGiveUp: (() -> Void)?

    public static let defaultSpinnerDelay: TimeInterval = 0.4

    private let pool: VideoPlayerPool
    private let spinnerDelay: TimeInterval
    /// Runs the retry after the frame is applied: the next main-queue turn on iOS.
    private let post: (@escaping @MainActor () -> Void) -> Void
    private var spec: VideoShowingSpec?
    private var request: (key: String, url: URL, own: Bool, waits: Bool)?
    private var lease: (key: String, priority: PoolPriority, eviction: UUID, own: Bool)?
    /// The open the pending retry belongs to; a later open makes it stale.
    private var openID = 0
    private var retryPending = false
    private var waitToken: UUID?
    /// The pool key of this showing when the surface gives none (OD-15).
    private let ownKey = "media-video-\(UUID().uuidString)"
    private var statusObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var spinnerTask: Task<Void, Never>?
    /// A start seek waits for the item to be ready, or is on its way: the player starts once it
    /// lands, so it never plays on from where the pool left it, nor from 0.
    private var seekPending = false
    private(set) var pendingStartMs: Int64?
    private(set) var wantsPlaying = false
    private var appPaused = false
    private var resumeWhenActive = false

    public init(
        pool: VideoPlayerPool,
        spinnerDelay: TimeInterval = VideoShowing.defaultSpinnerDelay,
        post: @escaping (@escaping @MainActor () -> Void) -> Void = { task in
            DispatchQueue.main.async { MainActor.assumeIsolated { task() } }
        }
    ) {
        self.pool = pool
        self.spinnerDelay = spinnerDelay
        self.post = post
    }

    /// Mount and update in one: a new URL or key closes the old showing and opens the new one;
    /// otherwise the spec's loop, mute, volume and autoplay apply to the player held.
    public func show(_ spec: VideoShowingSpec) {
        guard let old = self.spec, old.url == spec.url, old.key == spec.key else {
            open(spec)
            return
        }
        self.spec = spec
        if old.loop != spec.loop { player?.setLooping(spec.loop) }
        if old.volume != spec.volume || old.muted != spec.muted {
            player?.setVolume(spec.volume)
            player?.setMuted(spec.muted)
        }
        if old.autoplay != spec.autoplay { setPlaying(spec.autoplay) }
    }

    /// The view's frame with this showing in it was applied: runs a pending retry.
    public func frameApplied() {
        guard retryPending else { return }
        retryPending = false
        attemptBorrow(retried: true)
    }

    /// The view drew the player's first frame.
    public func frameShown() {
        guard !firstFrameShown, failure == nil, let player else { return }
        firstFrameShown = true
        showSpinner = false
        spinnerTask?.cancel()
        onFirstFrame?()
        onReady?(player)
    }

    public func setPlaying(_ playing: Bool) {
        let changed = wantsPlaying != playing
        wantsPlaying = playing
        if changed, let waitToken {
            pool.updateWait(waitToken, wantsPlay: playing)
            // A waiting still asked to play tries to borrow at once.
            if playing { attemptBorrow(retried: true) }
        }
        defer { refreshState() }
        guard let player, failure == nil else { return }
        if appPaused {
            resumeWhenActive = playing
            player.pause()
            return
        }
        if playing, seekPending { return }
        if playing { player.play() } else { player.pause() }
    }

    /// The app resigned or became active. Going inactive pauses what is playing, or about to play
    /// once its start seek lands; coming back plays only that.
    public func setAppActive(_ active: Bool) {
        if !active {
            guard !appPaused else { return }
            appPaused = true
            resumeWhenActive = (player?.avPlayer.rate ?? 0) > 0 || (seekPending && wantsPlaying)
            player?.pause()
        } else {
            guard appPaused else { return }
            appPaused = false
            let resume = resumeWhenActive
            resumeWhenActive = false
            if resume { setPlaying(true) }
        }
    }

    /// The view left: gives the player back (or discards one of the showing's own key) and leaves
    /// the queue.
    public func close() {
        reset()
        appPaused = false
        resumeWhenActive = false
    }

    // MARK: - Private

    /// Ends the current showing but keeps the app's background state, so a new URL or key shown
    /// while inactive stays paused until `setAppActive(true)`.
    private func reset() {
        releasePlayer()
        spec = nil
        openID &+= 1
        retryPending = false
        firstFrameShown = false
        failure = nil
        showSpinner = false
        refreshState()
    }

    private func refreshState() {
        let next: VideoShowingState
        if let failure {
            next = .failed(failure)
        } else if let player {
            next = player.avPlayer.rate != 0 ? .playing(player) : .paused(player)
        } else if waitToken != nil {
            next = .waiting
        } else {
            next = .pending
        }
        if next != state { state = next }
    }

    private func open(_ spec: VideoShowingSpec) {
        reset()
        self.spec = spec
        guard let url = mediaUsableURL(spec.url) else {
            fail(.invalidURL)
            return
        }
        wantsPlaying = spec.autoplay
        request = (spec.key ?? ownKey, url, spec.key == nil, spec.waitsForPlayer && !spec.priority.isStage1)
        attemptBorrow(retried: false)
    }

    private func attemptBorrow(retried: Bool) {
        guard let spec, let request, lease == nil, player == nil else { return }
        defer { refreshState() }
        guard let player = pool.borrow(key: request.key, url: request.url, priority: spec.priority) else {
            if waitToken != nil { return }
            guard retried else {
                retryPending = true
                let id = openID
                post { [weak self] in
                    guard let self, self.openID == id else { return }
                    self.frameApplied()
                }
                return
            }
            waitOrGiveUp()
            return
        }
        // The pool took this showing out of its queue with the borrow.
        waitToken = nil
        retryPending = false
        let eviction = pool.observeEviction(of: request.key) { [weak self] in self?.evicted() }
        lease = (request.key, spec.priority, eviction, request.own)
        player.add(observer: self)
        // The volume first: setting it clears a mute.
        player.setVolume(spec.volume)
        player.setMuted(spec.muted)
        player.setLooping(spec.loop)
        if let start = spec.startMs ?? pool.takeResumeMs(for: request.key, player: player) {
            seekPending = true
            pendingStartMs = max(start, 0)
        }
        if let item = player.avPlayer.currentItem { watch(item) }
        watchRate(of: player.avPlayer)
        self.player = player
        seekToStartIfReady()
        setPlaying(wantsPlaying)
        if !spec.hasStill {
            let delay = spinnerDelay
            spinnerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, !Task.isCancelled, !self.firstFrameShown, self.failure == nil else { return }
                self.showSpinner = true
            }
        }
    }

    private func waitOrGiveUp() {
        defer { refreshState() }
        guard let request, request.waits, let spec else {
            onGiveUp?()
            return
        }
        guard waitToken == nil else { return }
        waitToken = pool.wait(key: request.key, url: request.url, priority: spec.priority, wantsPlay: wantsPlaying) {
            [weak self] in
            // A wake after the showing closed or got a player does nothing.
            guard let self, self.waitToken != nil else { return }
            self.attemptBorrow(retried: true)
        }
    }

    private func seekToStartIfReady() {
        guard let video = player, let startMs = pendingStartMs, video.avPlayer.currentItem?.status == .readyToPlay
        else { return }
        pendingStartMs = nil
        video.avPlayer.seek(
            to: CMTime(value: startMs, timescale: 1_000), toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player === video, self.seekPending else { return }
                self.seekPending = false
                self.setPlaying(self.wantsPlaying)
            }
        }
    }

    private func releasePlayer() {
        let leaving = player
        leaving?.remove(observer: self)
        unwatch()
        if let lease {
            pool.removeEvictionObserver(lease.eviction, for: lease.key)
            if let leaving {
                if lease.own {
                    leaving.pause()
                    pool.discard(key: lease.key, player: leaving)
                } else {
                    pool.giveBack(key: lease.key, player: leaving, priority: lease.priority)
                }
            }
        }
        if let waitToken { pool.cancelWait(waitToken) }
        waitToken = nil
        request = nil
        lease = nil
        player = nil
        seekPending = false
        pendingStartMs = nil
    }

    private func watch(_ item: AVPlayerItem) {
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .readyToPlay else { return }
            Task { @MainActor in self?.seekToStartIfReady() }
        }
    }

    /// A play or pause from the native controls sets the play intent (decision 2b). Read on the
    /// next turn, so the pool's own pause of a player it takes back is not heard. The drop to 0 at
    /// the end of the item is not a pause.
    private func watchRate(of player: AVPlayer) {
        rateObserver = player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.player?.avPlayer === player else { return }
                self.refreshState()
                guard self.failure == nil, !self.seekPending,
                      self.request?.waits == true else { return }
                let playing = player.rate != 0
                if !playing, VideoPlayerPool.isFinished(player) { return }
                self.wantsPlaying = playing
            }
        }
    }

    private func unwatch() {
        rateObserver?.invalidate()
        rateObserver = nil
        spinnerTask?.cancel()
        spinnerTask = nil
        statusObserver?.invalidate()
        statusObserver = nil
    }

    /// The pool took the player back, or re-pointed it for another holder: the still shows again
    /// and the showing waits, or gives up.
    private func evicted() {
        player?.remove(observer: self)
        unwatch()
        if let lease { pool.removeEvictionObserver(lease.eviction, for: lease.key) }
        lease = nil
        player = nil
        seekPending = false
        pendingStartMs = nil
        firstFrameShown = false
        showSpinner = false
        waitOrGiveUp()
        refreshState()
    }

    private func fail(_ cause: VideoShowingFailure) {
        guard failure == nil else { return }
        failure = cause
        showSpinner = false
        spinnerTask?.cancel()
        // A failed showing plays nothing: its player goes back now, so a waiter starts (OD-24).
        releasePlayer()
        refreshState()
        onFailure?(cause)
    }

    // MARK: - DigiaVideoPlayerObserver

    public func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) {
        guard player === self.player else { return }
        fail(.player(failure))
    }

    public func videoPlayerDidEnd(_ player: DigiaVideoPlayer) {
        guard player === self.player else { return }
        onEnded?()
    }

    // MARK: - Test seams

    var isWaiting: Bool { waitToken != nil }
}

/// A rail card's player handed to the story viewer: one `.onScreen` hold the viewer's page takes
/// over, so the player is never freed or reused in between. `release` gives that hold back.
@MainActor
public final class StoryHandover {
    public let key: String
    public let player: DigiaVideoPlayer
    private let pool: VideoPlayerPool
    private var released = false

    init(key: String, player: DigiaVideoPlayer, pool: VideoPlayerPool) {
        self.key = key
        self.player = player
        self.pool = pool
    }

    public func release() {
        guard !released else { return }
        released = true
        pool.giveBack(key: key, player: player, priority: .onScreen)
    }
}

/// The handover a tap on a rail card starts: only a video card that is playing and holds its
/// player hands it over; any other tap opens the viewer fresh. `url` is nil for a card that is
/// not a usable video.
@MainActor
public func storyRailHandover(url: URL?, playing: Bool, key: String, pool: VideoPlayerPool) -> StoryHandover? {
    guard playing, let url, let held = pool.heldPlayer(for: key),
          let player = pool.borrow(key: key, url: url, priority: .onScreen) else { return nil }
    guard player === held else {
        // Not the card's player any more (re-pointed): nothing to hand over.
        pool.giveBack(key: key, player: player, priority: .onScreen)
        return nil
    }
    return StoryHandover(key: key, player: player, pool: pool)
}
