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
    /// On decoder busy at open, take another video's player (`VideoPlayerPool.replaceForDecoderBusy`);
    /// false shows the still and takes nobody's.
    public var replaceOnDecoderBusy: Bool
    /// Where an opened player is put; nil keeps the pool's playhead, so a remount resumes.
    public var startMs: Int64?
    /// Whether something better than a spinner shows before the first frame (a usable still, or a
    /// bare view whose caller draws its own). Only when not does the spinner come.
    public var hasStill: Bool
    /// Opts in to the pool's session negative cache (`VideoPlayerPool.recordFailure`): a link that
    /// failed with a remembered HTTP 4xx (not 408, 429, 416) or as an invalid URL fails at once with that failure, with no
    /// borrow and no request. Off, the link is tried as always. Set after `init`, so the
    /// initializer is unchanged.
    public var usesNegativeCache = false
    /// Opts in to holding the first-frame report while the start seek (`startMs`, a kept playhead)
    /// is pending or in flight: `frameShown()` then waits, and the seek's completion reports it.
    /// Without it a player that opens at 0 and is sought a moment later shows frame 0 first (the
    /// still is dropped for it) and then jumps. Off, the report is immediate, as always. Set after
    /// `init`, so the initializer is unchanged.
    public var holdsFirstFrameForStartSeek = false

    public init(
        url: String, key: String? = nil, priority: PoolPriority = .onScreen, loop: Bool = false,
        muted: Bool = true, volume: Float = 1, autoplay: Bool = true, replaceOnDecoderBusy: Bool = true,
        startMs: Int64? = nil, hasStill: Bool = false
    ) {
        self.url = url
        self.key = key
        self.priority = priority
        self.loop = loop
        self.muted = muted
        self.volume = volume
        self.autoplay = autoplay
        self.replaceOnDecoderBusy = replaceOnDecoderBusy
        self.startMs = startMs
        self.hasStill = hasStill
    }
}

/// Why a showing failed. Each SDK maps it to its own health cause.
public enum VideoShowingFailure: Error, Equatable, Sendable {
    /// The URL is not usable; nothing was borrowed.
    case invalidURL
    /// The player's failure. Never `.network`: a network failure waits and tries again (rule 11).
    case player(VideoFailure)
}

/// Where a showing is, the same five cases on every engine. `playing` and `paused` follow the
/// player's `timeControlStatus` (a stall still counts as playing).
public enum VideoShowingState: Equatable {
    /// On its still with no player, after having one: its player was taken (a replacement, or a
    /// re-point), its decoder was busy, or the OS reclaimed the decoder of a ready item. Until it
    /// borrows again (`setPlaying(true)` or a new open), fails or closes (rule 4). Nothing queues
    /// behind it: the name is Android's `VideoShowingState.Waiting`.
    case waiting
    /// Before its first borrow of the current URL: no player yet, the still shows.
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
/// 1. `show` borrows under the key and rank; an unusable URL fails at once, with no borrow. A
///    borrow always gets a player (no live-player ceiling, no queue).
/// 2. Decoder busy before the item was ready (`VideoFailure.decoderBusy`): with
///    `replaceOnDecoderBusy` the pool takes another video's player and this one plays on a new
///    item, from where it was. Otherwise, or with nothing to take, the hold goes back and the
///    still shows (`waiting`), with no failed box and no `onFailure`.
/// 3. Wants to play: autoplay or the user (`setPlaying`, or a play or pause from the native
///    controls of a Stage-2 video, heard on the player's `timeControlStatus`; a play from them is
///    `userPlay`, heard as `videoPlayerPlayedByOther`). The end of the video is not a pause.
/// 4. No player after eviction (the pool's eviction observer: a replacement took it, or a
///    re-point, R2-06c), or after decoder busy, or after the OS reclaimed the decoder of a ready
///    item: the still shows (`waiting`) and nothing is retried by itself. It borrows again only
///    when shown again: `setPlaying(true)` (a tap, or autoplay turned on) or a new open. The
///    playhead is kept (`takeResumeMs`, decision 2a). A plain update with the same spec does not
///    borrow, so two videos never take turns taking each other's player.
/// 5. Start: a Stage-2 video's kept playhead (taken, busy or reclaimed) wins over `startMs`, which
///    a plain remount follows; a story page always restarts. The player starts once the seek lands.
/// 6. Failure: the player goes back at once; `onFailure` once per opened URL. HTTP and decode
///    failures, and an unusable URL, fail so; a network failure does not, before the first frame
///    or after it (rule 11). A cached head plays offline before that wait begins (the range cache).
///    An HTTP 4xx or an invalid URL is also remembered by the pool (`recordFailure`); a spec that
///    opts in (`usesNegativeCache`) fails at once with the remembered failure, with no borrow.
/// 7. `close` gives back the hold (or discards a player of its own key).
/// 8. `setAppActive(false)` pauses what wants to play; `true` resumes only that.
/// 9. `showSpinner` after `spinnerDelay` with no first frame, only without a still, and never for
///    an item with no video track (an audio-only file: the still stays, its sound plays). An item
///    whose video tracks none can be decoded (which AVFoundation does not fail, it plays the sound)
///    fails as `.decode` as soon as it is ready, from the player (`DigiaVideoPlayer.failIfUndecodable`).
///    No video that AVPlayer accepts and plays is failed for lacking a first frame. A new item on
///    the held player (an origin with no size, played from the network) shows the still until its
///    own first frame.
/// 10. One Digia video makes sound at a time (`VideoPlayerPool.sound`). A showing whose player is
///    audible (not muted, volume above 0) and playing claims the sound. The video that loses it to
///    another, or is refused it, has its player muted and gets `onMutedByOther`. A story page and
///    a change the user made (a level written by the controls, an update that turned the sound on)
///    claim it as the user's choice and take it from anyone; anything else (a mount, autoplay, a
///    resume) is authored and never takes it from a user's choice. A play from the view's own
///    controls (`userPlay`) is the user's too. A showing's own level writes are never taken for
///    the user's. The sound is let go when the player stops being audible or playing, or is given
///    back, or while the player has waited for data for `stallReleaseDelay` (it is taken again,
///    for the same reason, when it plays on). A player whose item has no audio track is never
///    audible. When the sound moves to another showing of the same player (a story's next page, a
///    replay, a rail card's handover) nothing is muted: the sound goes on there. A showing that
///    gives its player up while another showing of it still plays it audibly hands the sound to
///    that one. Another app's audio already playing while no Digia video holds the sound (AV-03):
///    a video that would claim it by itself (not a user unmute or play) plays on muted instead,
///    gets `onMutedByOther`, and the session is left mixing; the other app stopping changes nothing.
/// 11. A video that showed its first frame and then waits for data (`timeControlStatus` waiting
///    to play to minimize stalls, or for the network, below) for `stallSpinnerDelay` shows
///    `showSpinner` over its last frame, also with a still. It goes when the video plays again, is
///    paused or the app is inactive, fails, closes or opens another URL. A network failure is no
///    failure, before the first frame as after it: no `failure`, no `onFailure`, no failed box.
///    The showing keeps its player and its still or last frame, waits, and tries again when the
///    device's network comes back, and every `networkRetryDelay` seconds meanwhile (doubling, up
///    to 30 s), since a bad connection or a server fault leaves the network's path up and nothing
///    to hear. Each try gives the hold back and borrows again, from where it stopped (a story page
///    from its start); the wait ends when the video plays. Before the first frame the wait shows
///    `showSpinner` after `stallSpinnerDelay` too, also with a still, and it goes the same way. An
///    unreachable host reads as no network, so such a video waits with its spinner instead of
///    failing: the surface's own time bounds it (a story page's, a PiP's). HTTP and decode
///    failures fail as before, and so does an undecodable track (rule 9).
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
    /// A showing that had a player is on its still without one: its player was taken, its decoder
    /// was busy, or the OS reclaimed it. Matches Android `Listener.onGiveUp`.
    public var onGiveUp: (() -> Void)?
    /// Another Digia video took this showing's sound, or this showing tried to be audible and was
    /// refused (rule 10). Its player is muted; the surface shows itself muted, without reporting a
    /// click.
    public var onMutedByOther: (() -> Void)?

    public static let defaultSpinnerDelay: TimeInterval = 0.4
    /// Not used any more: no video waits for a first frame before it fails (rule 9).
    @available(*, deprecated, message: "Nothing waits for a first frame any more: a video track no decoder can read fails as .decode up front.")
    public static let defaultFirstFrameTimeout: TimeInterval = 3
    /// How long an owner may wait for data before it gives the sound back (rule 10).
    public static let defaultStallReleaseDelay: TimeInterval = 3
    /// How long a video that showed its first frame waits for data before the spinner shows over it
    /// (rule 11).
    public static let defaultStallSpinnerDelay: TimeInterval = 1
    /// How long a video held for a network failure waits for its first new try; each next wait
    /// doubles, up to 30 s (rule 11).
    public static let defaultNetworkRetryDelay: TimeInterval = 5
    private static let maxNetworkRetryDelay: TimeInterval = 30

    private let pool: VideoPlayerPool
    private let spinnerDelay: TimeInterval
    private let stallReleaseDelay: TimeInterval
    private let stallSpinnerDelay: TimeInterval
    private let networkRetryDelay: TimeInterval
    private var spec: VideoShowingSpec?
    private var request: (key: String, url: URL, own: Bool)?
    private var lease: (key: String, priority: PoolPriority, eviction: UUID, own: Bool)? {
        didSet {
            // The safety net follows the lease: one guard per held lease, disarmed with it.
            guard let lease else {
                leaseGuard?.disarm()
                leaseGuard = nil
                return
            }
            if let leaseGuard { leaseGuard.update(priority: lease.priority) } else {
                leaseGuard = LeaseGuard(pool: pool, lease: lease)
            }
        }
    }
    /// Gives the pool hold back if this showing is deallocated while still holding it, which is
    /// when its view left without `close()` (no `onDisappear`): nothing else would release it.
    private var leaseGuard: LeaseGuard?
    /// Where the player was when decoder busy made the showing give it back; the next borrow
    /// resumes there.
    private var lostAtMs: Int64?
    /// The showing had a player and is on its still without one (evicted, decoder busy, reclaimed):
    /// its state is `waiting`, not `pending`, until it borrows again, fails or closes.
    private var lostPlayer = false
    /// A decoder-busy replacement was already made for the current grant: a second busy shows the
    /// still instead of taking another player.
    private var replacedThisGrant = false
    /// The current item reached `readyToPlay`: a decoder-busy failure after that is the OS
    /// reclaiming the decoder, which never replaces.
    private var itemWasReady = false
    /// The pool key of this showing when the surface gives none (OD-15).
    private let ownKey = "media-video-\(UUID().uuidString)"
    private var statusObserver: NSKeyValueObservation?
    private var tracksObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var spinnerTask: Task<Void, Never>?
    /// The current item has no video track: nothing to wait for, so no spinner (rule 9).
    private var noVideoTrack = false
    /// Where the player was when it failed for the network; the retry starts there (rule 11).
    private var failedAtMs: Int64?
    /// The pool's `whenNetworkReturns` token while a network failure waits to try again.
    private var networkRetry: UUID?
    /// The video failed for the network, with or without a first frame: it keeps its player and its
    /// still or last frame and tries again (rule 11). Until it plays again, or fails, closes or
    /// gives up.
    private var networkStall = false
    /// Tries again every `networkRetryDelay`, growing, while `networkStall`.
    private var networkRetryTask: Task<Void, Never>?
    /// How many tries a `networkStall` has scheduled; sets the next wait.
    private var networkRetries = 0
    /// The player is waiting for data (`timeControlChanged`), not for the network failure above.
    private var dataStall = false
    /// Waits `stallSpinnerDelay` of a stall before the spinner shows (rule 11).
    private var stallSpinnerTask: Task<Void, Never>?
    /// A start seek waits for the item to be ready, or is on its way: the player starts once it
    /// lands, so it never plays on from where the pool left it, nor from 0.
    private var seekPending = false
    /// `frameShown()` came while the start seek was pending and the spec holds the report for it.
    private var frameShownWaitsForSeek = false
    private(set) var pendingStartMs: Int64?
    private(set) var wantsPlaying = false
    private var appPaused = false
    private var resumeWhenActive = false
    /// A later Digia video started playing (Scenario 3B, `VideoPlayerPool.playback`): this one is
    /// paused until that one lets go, still meaning to play.
    private(set) var pausedByPreemption = false
    /// This showing owns the pool's sound.
    private(set) var ownsSound = false
    /// The user played (`userPlay`) and the sound that play makes is not claimed yet: the player
    /// starts a moment later, when its item is ready.
    private var userPlayed = false
    /// The owner waited for data for `stallReleaseDelay` and gave the sound back, for this reason,
    /// until it plays again.
    private var stallReleasedReason: SoundOwner.Reason?
    private var stallTask: Task<Void, Never>?
    /// What the pool's `SoundOwner` holds for this showing (the showing itself is not a public
    /// `SoundClaimant`).
    private lazy var soundClaim = SoundClaim(self)
    /// What the pool's `PlaybackOwner` holds for this showing.
    private lazy var playbackClaim = PlaybackClaim(self)
    /// The engine muted this audible player because another video took or refused it the sound;
    /// cleared once the user or the host sets a level, so only the engine's own mute is undone.
    private var silencedByOther = false
    /// When the player last went from playing to paused while this showing wanted it playing: the
    /// system's pause for an interruption can reach `watchRate` before the interruption does.
    private var playingPausedAt: Date?
    /// An audio session interruption began while this showing meant to play, and has not ended:
    /// a pause the system makes meanwhile (a hard interruption, a host's non-mixable `.playback`)
    /// is not the user's, and the video plays on, muted, when it ends (R-18).
    private(set) var interrupted = false
    /// `AVAudioSession.interruptionNotification`, removed in `deinit`.
    private nonisolated(unsafe) var interruptionObserver: NSObjectProtocol?

    private final class SoundClaim: SoundClaimant {
        private(set) weak var showing: VideoShowing?
        init(_ showing: VideoShowing) { self.showing = showing }
        func soundTaken(by newOwner: SoundClaimant) { showing?.soundTaken(by: newOwner) }
        func soundReturned() -> Bool { showing?.soundReturned() ?? false }
    }

    private final class PlaybackClaim: PlaybackClaimant {
        private(set) weak var showing: VideoShowing?
        init(_ showing: VideoShowing) { self.showing = showing }
        var playbackPlayer: DigiaVideoPlayer? { showing?.player }
        func playbackPreempted(by newOwner: PlaybackClaimant) { showing?.playbackPreempted() }
        func playbackResumed() -> Bool { showing?.playbackResumed() ?? false }
    }

    /// The player of the showing behind a sound claim, for `VideoPlayerPool.debugSnapshot`.
    static func debugPlayer(of claimant: SoundClaimant) -> DigiaVideoPlayer? {
        (claimant as? SoundClaim)?.showing?.player
    }

    public init(
        pool: VideoPlayerPool, spinnerDelay: TimeInterval = VideoShowing.defaultSpinnerDelay,
        stallSpinnerDelay: TimeInterval = VideoShowing.defaultStallSpinnerDelay,
        networkRetryDelay: TimeInterval = VideoShowing.defaultNetworkRetryDelay,
        stallReleaseDelay: TimeInterval = VideoShowing.defaultStallReleaseDelay
    ) {
        self.pool = pool
        self.spinnerDelay = spinnerDelay
        self.stallSpinnerDelay = stallSpinnerDelay
        self.networkRetryDelay = networkRetryDelay
        self.stallReleaseDelay = stallReleaseDelay
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = AVAudioSession.InterruptionOptions(
                rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated {
                switch type {
                case .began: self?.interruptionBegan()
                case .ended: self?.interruptionEnded(shouldResume: options.contains(.shouldResume))
                default: break
                }
            }
        }
    }

    deinit {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
    }

    /// Kept so a caller that passes `firstFrameTimeout` still builds: the value is ignored.
    @available(*, deprecated, message: "firstFrameTimeout is ignored: a video track no decoder can read now fails as .decode up front.")
    public convenience init(
        pool: VideoPlayerPool, spinnerDelay: TimeInterval = VideoShowing.defaultSpinnerDelay,
        stallSpinnerDelay: TimeInterval = VideoShowing.defaultStallSpinnerDelay,
        networkRetryDelay: TimeInterval = VideoShowing.defaultNetworkRetryDelay,
        stallReleaseDelay: TimeInterval = VideoShowing.defaultStallReleaseDelay,
        firstFrameTimeout: TimeInterval
    ) {
        self.init(
            pool: pool, spinnerDelay: spinnerDelay, stallSpinnerDelay: stallSpinnerDelay,
            networkRetryDelay: networkRetryDelay, stallReleaseDelay: stallReleaseDelay)
    }

    /// Mount and update in one: a new URL or key closes the old showing and opens the new one;
    /// otherwise the spec's loop, mute, volume and autoplay apply to the player held. A changed
    /// `priority` moves the pool hold to the new rank in place (`VideoPlayerPool.reRank`): the same
    /// player, no reopen and no new first frame. A showing that moves up (a held neighbour that
    /// becomes the page) writes its own mute, volume and loop again and claims its sound: the story
    /// plan driver mutes the neighbours it keeps ready behind the showing's back, and nothing else
    /// would put the authored level back.
    public func show(_ spec: VideoShowingSpec) {
        guard let old = self.spec, old.url == spec.url, old.key == spec.key else {
            open(spec)
            return
        }
        self.spec = spec
        if reRankLease(to: spec.priority) {
            silencedByOther = false
            writeLevel(of: player, volume: spec.volume, muted: spec.muted)
            player?.setLooping(spec.loop)
        }
        if old.loop != spec.loop { player?.setLooping(spec.loop) }
        var soundTurnedOn = false
        if old.volume != spec.volume || old.muted != spec.muted {
            silencedByOther = false
            writeLevel(of: player, volume: spec.volume, muted: spec.muted)
            soundTurnedOn = (old.muted && !spec.muted) || (old.volume <= 0 && spec.volume > 0)
        }
        if old.autoplay != spec.autoplay { setPlaying(spec.autoplay) }
        // A plain re-show changes nothing about who plays: a preempted video stays paused.
        syncSound(userAction: soundTurnedOn)
    }

    /// Moves the held lease to `priority`. True when it moved up, which is when its level is
    /// written again; a showing with no player has no lease, and borrows at the spec's rank later.
    private func reRankLease(to priority: PoolPriority) -> Bool {
        guard let lease, let player, lease.priority != priority,
              pool.reRank(key: lease.key, player: player, from: lease.priority, to: priority) else { return false }
        self.lease = (lease.key, priority, lease.eviction, lease.own)
        return priority < lease.priority
    }

    /// The view drew the player's first frame.
    public func frameShown() {
        guard !firstFrameShown, failure == nil, let player else { return }
        // Opted in: the frame of the start position is the first one to show, not frame 0 before it.
        if seekPending, spec?.holdsFirstFrameForStartSeek == true {
            frameShownWaitsForSeek = true
            return
        }
        frameShownWaitsForSeek = false
        firstFrameShown = true
        showSpinner = false
        spinnerTask?.cancel()
        refreshStallSpinner()
        onFirstFrame?()
        onReady?(player)
    }

    public func setPlaying(_ playing: Bool) {
        if playing { claimPlayback() }
        applyPlaying(playing, byUser: false)
    }

    /// A play from the view's own controls (a tap on the still of a video that lost its player, the
    /// floater joining it again): a person's action, so the sound it makes is theirs (rule 10).
    public func userPlay() {
        claimPlayback()
        applyPlaying(true, byUser: true)
    }

    /// A pause from the view's own controls.
    public func userPause() {
        applyPlaying(false, byUser: true)
    }

    private func applyPlaying(_ playing: Bool, byUser: Bool) {
        wantsPlaying = playing
        if !playing { userPlayed = false } else if byUser { userPlayed = true }
        applyPlayState(playing)
        refreshState()
        refreshStallSpinner()
        syncSound(userAction: byUser && playing)
        // A pause lets the playback go: the video it preempted resumes (Scenario 3B). Only now,
        // once this player is paused and its sound let go, so the one below takes the sound
        // freely instead of taking it from this one, which would mute it and tell it (R-15).
        // Not while another showing of this very player is on the stack (a story page held to
        // pause over the rail card it took the player from): the page keeps the playback, paused,
        // so the card neither takes the pause for its own nor plays the page's player again. The
        // card resumes once the page lets the player go (R-17).
        if !playing, !holdsPlaybackForPeer { releasePlayback() }
    }

    /// Plays or pauses the held player as `applyPlaying` asks.
    private func applyPlayState(_ playing: Bool) {
        // A still asked to play is shown again: it borrows (rule 4).
        if playing, player == nil, failure == nil {
            attemptBorrow()
            return
        }
        guard let player, failure == nil else { return }
        if appPaused {
            resumeWhenActive = playing
            player.pause()
            return
        }
        if playing, seekPending { return }
        if playing, pausedByPreemption {
            player.pause()
            return
        }
        if playing { player.play() } else { player.pause() }
    }

    /// The app resigned or became active. Going inactive pauses what wants to play; coming
    /// back plays only that.
    public func setAppActive(_ active: Bool) {
        if !active {
            guard !appPaused else { return }
            appPaused = true
            resumeWhenActive = wantsPlaying && player != nil
            player?.pause()
            refreshStallSpinner()
            syncSound()
        } else {
            guard appPaused else { return }
            appPaused = false
            let resume = resumeWhenActive
            resumeWhenActive = false
            // Only this video resumes: backgrounding never handed the playback on (Scenario 3B).
            // Not a player another showing of it drives (a rail card under its story page): that
            // one resumes it, or keeps it paused (R-17).
            if resume, !playerDrivenByAnother { applyPlaying(true, byUser: false) }
        }
    }

    /// The view left: gives the player back (or discards one of the showing's own key).
    public func close() {
        // The player is paused and given back and the sound let go first; only then does the
        // video below resume, so it takes the sound freely (R-02).
        reset()
        releasePlayback()
        interrupted = false
        appPaused = false
        resumeWhenActive = false
    }

    // MARK: - Private

    /// Ends the current showing but keeps the app's background state, so a new URL or key shown
    /// while inactive stays paused until `setAppActive(true)`.
    private func reset() {
        cancelNetworkRetry()
        releasePlayer()
        spec = nil
        lostPlayer = false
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
            // `timeControlStatus`, not `rate`: a stalled player (waiting for data) has rate 0 but
            // still means to play, so it reads as playing, not paused.
            next = player.avPlayer.timeControlStatus != .paused ? .playing(player) : .paused(player)
        } else {
            next = lostPlayer ? .waiting : .pending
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
        request = (spec.key ?? ownKey, url, spec.key == nil)
        // A mount that autoplays starts playing: it takes the playback as it borrows (Scenario 3B,
        // `attemptBorrow(claiming:)`). One that does not lets go of what the previous URL held.
        // A new URL that autoplays keeps it, so the video below never flashes on and off (R-02).
        if !spec.autoplay { releasePlayback() }
        attemptBorrow(claiming: spec.autoplay)
    }

    /// `claiming`: the showing starts playing with this borrow and takes the playback (a mount that
    /// autoplays). It does so once the player is held, so a page that took over a rail card's
    /// player is seen to share it, and before the player plays or claims the sound, so the video it
    /// preempts pauses and lets the sound go first (R-16): a warm, ready player starts at once.
    private func attemptBorrow(claiming: Bool = false) {
        guard let spec, let request, lease == nil, player == nil else { return }
        defer {
            refreshState()
            refreshStallSpinner()
        }
        let player: DigiaVideoPlayer
        if spec.usesNegativeCache {
            switch pool.borrowUnlessKnownFailed(key: request.key, url: request.url, priority: spec.priority) {
            case let .success(granted): player = granted
            case let .failure(known):
                fail(known)
                return
            }
        } else {
            player = pool.borrow(key: request.key, url: request.url, priority: spec.priority)
        }
        lostPlayer = false
        let eviction = pool.observeEviction(of: request.key) { [weak self] in self?.evicted() }
        lease = (request.key, spec.priority, eviction, request.own)
        player.add(observer: self)
        writeLevel(of: player, volume: spec.volume, muted: spec.muted)
        player.setLooping(spec.loop)
        replacedThisGrant = false
        let lost = lostAtMs
        lostAtMs = nil
        let taken = pool.takeKeptMs(for: request.key, player: player)
        let idle = pool.takeResumeMs(for: request.key, player: player)
        // A story page always restarts: it ignores a kept playhead. A Stage-2 video comes back
        // where it was taken or stopped, which beats its own start; a plain remount follows it.
        let resume = spec.priority.isStage1 ? spec.startMs ?? idle : taken ?? lost ?? spec.startMs ?? idle
        if let start = resume {
            seekPending = true
            pendingStartMs = max(start, 0)
        }
        if let item = player.avPlayer.currentItem { watch(item) }
        watchRate(of: player.avPlayer)
        dataStall = Self.isWaitingForData(player.avPlayer)
        self.player = player
        leaseGuard?.player = player
        if claiming { claimPlayback() }
        seekToStartIfReady()
        applyPlaying(wantsPlaying, byUser: false)
        if !spec.hasStill {
            let delay = spinnerDelay
            spinnerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, !Task.isCancelled, !self.firstFrameShown, self.failure == nil, !self.noVideoTrack
                else { return }
                self.showSpinner = true
            }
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
                self.applyPlaying(self.wantsPlaying, byUser: false)
                if self.frameShownWaitsForSeek { self.frameShown() }
            }
        }
    }

    private func releasePlayer() {
        releaseLease()
        request = nil
        lostAtMs = nil
    }

    /// Gives the hold back (or discards a player of the showing's own key) but keeps the request,
    /// so the showing can borrow again when shown again.
    private func releaseLease() {
        let leaving = player
        releaseSound(handingOver: true)
        silencedByOther = false
        playingPausedAt = nil
        forgetPlayState()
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
        lease = nil
        player = nil
        seekPending = false
        frameShownWaitsForSeek = false
        pendingStartMs = nil
        itemWasReady = false
    }

    private func watch(_ item: AVPlayerItem) {
        itemWasReady = false
        noVideoTrack = false
        statusObserver?.invalidate()
        tracksObserver?.invalidate()
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .readyToPlay else { return }
            Task { @MainActor in
                guard let self, self.player?.avPlayer.currentItem === item else { return }
                self.itemWasReady = true
                self.seekToStartIfReady()
                self.tracksKnown(of: item)
            }
        }
        // A video that has sound can take it once its tracks are known. A stream may list them only after
        // it plays, when no other change would bring the showing back to the sound.
        tracksObserver = item.observe(\.tracks, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player?.avPlayer.currentItem === item else { return }
                self.syncSound()
                self.tracksKnown(of: item)
            }
        }
    }

    /// An item whose tracks are known and hold no video shows its still, with no spinner (rule 9).
    private func tracksKnown(of item: AVPlayerItem) {
        guard !noVideoTrack, !item.tracks.isEmpty, !item.tracks.contains(where: { $0.assetTrack?.mediaType == .video })
        else { return }
        noVideoTrack = true
        spinnerTask?.cancel()
        showSpinner = false
        VideoEngineDebug.log("showing: item has no video track, the still stays")
    }

    /// A play or pause from the native controls sets the play intent (decision 2b). Read on the
    /// next turn, so the pool's own pause of a player it takes back is not heard. Heard on
    /// `timeControlStatus`, not `rate`: a network stall drops the rate to 0 while the player is
    /// still waiting to play, and taking that for a pause made a stalled video stay paused after
    /// the app came back. The drop at the end of the item is not a pause, and neither is the
    /// showing's own pause while the app is inactive.
    private func watchRate(of player: AVPlayer) {
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.player?.avPlayer === player else { return }
                self.refreshState()
                self.timeControlChanged(
                    stalled: player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                    stalledForData: Self.isWaitingForData(player))
                // It plays again: the network wait of rule 11 is over.
                if self.networkStall, player.timeControlStatus == .playing { self.cancelNetworkRetry() }
                // A failed item reads as paused, which is not the user's pause.
                // Nor is a pause the system makes during an interruption (R-18), nor one another
                // showing of this same player makes while it holds the playback (R-17).
                guard self.failure == nil, !self.networkStall, !self.seekPending, !self.appPaused,
                      !self.pausedByPreemption, !self.interrupted, !self.playerDrivenByAnother,
                      self.spec?.priority.isStage1 == false else { return }
                let playing = player.timeControlStatus != .paused
                if !playing, VideoPlayerPool.isFinished(player) { return }
                if !playing, self.wantsPlaying { self.playingPausedAt = Date() }
                self.wantsPlaying = playing
            }
        }
    }

    private func unwatch() {
        rateObserver?.invalidate()
        rateObserver = nil
        spinnerTask?.cancel()
        spinnerTask = nil
        stallSpinnerTask?.cancel()
        stallSpinnerTask = nil
        statusObserver?.invalidate()
        statusObserver = nil
        tracksObserver?.invalidate()
        tracksObserver = nil
    }

    /// The pool took the player back, or re-pointed it for another holder: the still shows again,
    /// and the showing borrows again only when shown again (rule 4).
    private func evicted() {
        cancelNetworkRetry()
        releaseSound()
        forgetPlayState()
        player?.remove(observer: self)
        unwatch()
        if let lease { pool.removeEvictionObserver(lease.eviction, for: lease.key) }
        lease = nil
        player = nil
        seekPending = false
        frameShownWaitsForSeek = false
        pendingStartMs = nil
        itemWasReady = false
        firstFrameShown = false
        showSpinner = false
        lostPlayer = true
        refreshState()
        releasePlayback()
        onGiveUp?()
    }

    /// Decoder busy (rule 2): before the item was ready, replace by the spec's prop; otherwise, or
    /// with nothing to take, give the hold back and show the still, keeping the playhead.
    private func decoderBusy(_ player: DigiaVideoPlayer) {
        guard let spec, let lease else { return }
        let time = player.avPlayer.currentTime()
        let playhead: Int64? = !VideoPlayerPool.isFinished(player.avPlayer) && time.isNumeric && time.seconds > 0
            ? Int64(time.seconds * 1_000) : nil
        let resumeAt = pendingStartMs ?? playhead
        var reported = false
        if !itemWasReady, !replacedThisGrant, spec.replaceOnDecoderBusy {
            replacedThisGrant = true
            reported = true
            if let fresh = pool.replaceForDecoderBusy(key: lease.key, priority: lease.priority, replace: true) {
                // The same player on a new item of the same URL.
                statusObserver?.invalidate()
                // A new item resets the player (volume 1, unmuted, no loop): put the authored
                // state back, as `attemptBorrow` does.
                writeLevel(of: fresh, volume: spec.volume, muted: spec.muted)
                fresh.setLooping(spec.loop)
                if let start = resumeAt {
                    seekPending = true
                    pendingStartMs = start
                }
                if let item = fresh.avPlayer.currentItem { watch(item) }
                seekToStartIfReady()
                applyPlaying(wantsPlaying, byUser: false)
                return
            }
        }
        if !reported { pool.reportDecoderBusy(replaced: false) }
        cancelNetworkRetry()
        releaseLease()
        lostAtMs = resumeAt
        firstFrameShown = false
        showSpinner = false
        lostPlayer = true
        refreshState()
        // On its still: the playback goes on below, once the player and the sound are let go.
        releasePlayback()
        onGiveUp?()
    }

    private func fail(_ cause: VideoShowingFailure) {
        guard failure == nil else { return }
        // Every showing records, whether or not it opted in; only an opted-in one reads it (P2).
        if let url = request?.url { pool.recordFailure(cause, for: url) }
        failure = cause
        showSpinner = false
        spinnerTask?.cancel()
        endNetworkStall()
        // A failed showing plays nothing: its player goes back now, its sound with it, and only
        // then does the playback go on below.
        releasePlayer()
        refreshState()
        releasePlayback()
        onFailure?(cause)
    }

    private func cancelNetworkRetry() {
        endNetworkStall()
        failedAtMs = nil
    }

    /// The video failed for the network (rule 11), before its first frame or after it: no failure.
    /// The player and its still or last frame stay held, the spinner comes after `stallSpinnerDelay`,
    /// and it tries again when the network returns and on a growing timer, from `position`.
    private func holdForNetwork(at position: Int64?) {
        if let position { failedAtMs = position }
        networkStall = true
        armNetworkRetry()
        refreshStallSpinner()
    }

    /// Makes sure the next try is awaited: the network's return, and the timer.
    private func armNetworkRetry() {
        if networkRetry == nil {
            networkRetry = pool.whenNetworkReturns { [weak self] in
                self?.networkRetry = nil
                self?.retryNetworkStall()
            }
        }
        guard networkRetryTask == nil else { return }
        let wait = min(networkRetryDelay * Double(1 << min(networkRetries, 8)), max(Self.maxNetworkRetryDelay, networkRetryDelay))
        networkRetries += 1
        networkRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.networkRetryTask = nil
            self.retryNetworkStall()
        }
    }

    /// A held network wait tries again: the hold goes back and is borrowed again, so a failed item
    /// is replaced by the pool and the new one starts where the video stopped. The wait goes on
    /// (`armNetworkRetry`) until the video plays.
    private func retryNetworkStall() {
        guard networkStall, spec != nil, request != nil else { return }
        networkRetryTask?.cancel()
        networkRetryTask = nil
        let position = failedAtMs
        releaseLease()
        lostAtMs = position
        attemptBorrow()
        armNetworkRetry()
    }

    /// The network wait of rule 11 is over: the video plays, failed otherwise, or was given up.
    /// Only the wait's own state: the playback is not let go here. A video that plays again keeps
    /// it (the one below stays paused), and one that fails, closes or is given up lets it go
    /// itself, after its player and its sound (R-02).
    private func endNetworkStall() {
        networkStall = false
        networkRetries = 0
        networkRetryTask?.cancel()
        networkRetryTask = nil
        if let networkRetry { pool.cancelNetworkReturn(networkRetry) }
        networkRetry = nil
        refreshStallSpinner()
    }

    // MARK: - Playback (Scenario 3B)

    /// Takes the playback focus: the video playing before pauses, unless it plays this very player.
    private func claimPlayback() {
        // A closed or failed showing plays nothing: on top, it would pause the video below for good.
        guard spec != nil, failure == nil else { return }
        pausedByPreemption = false
        pool.playback.claim(playbackClaim)
    }

    /// Lets the playback go (an end, a failure, a lost player): the video below resumes.
    private func releasePlayback() {
        pausedByPreemption = false
        pool.playback.release(playbackClaim)
    }

    /// Another showing of this very player holds the playback (a story page that took over a rail
    /// card's player): it drives the player, so its plays and pauses are not this showing's (R-17).
    private var playerDrivenByAnother: Bool {
        guard let player, let owner = pool.playback.currentOwner, owner !== playbackClaim else { return false }
        return owner.playbackPlayer === player
    }

    /// This showing holds the playback and another showing of its very player is on the stack
    /// below it (a story page over the rail card it took the player from): paused, it keeps the
    /// playback, so the player stays its own until it closes, fails or gives the player up (R-17).
    private var holdsPlaybackForPeer: Bool {
        guard spec != nil, failure == nil, let player, pool.playback.currentOwner === playbackClaim else { return false }
        return pool.playback.isShared(player, besides: playbackClaim)
    }

    /// A later video took the playback: pause, still meaning to play, and let the sound go.
    private func playbackPreempted() {
        pausedByPreemption = true
        player?.pause()
        refreshState()
        refreshStallSpinner()
        syncSound()
    }

    /// The video above let go: play again where this one paused. False when it cannot play.
    private func playbackResumed() -> Bool {
        guard pausedByPreemption else {
            // Never preempted: the showing above it played this very player (a rail card under the
            // story page that took it over), and paused it or gave it up. This one plays it again.
            guard wantsPlaying, failure == nil else { return false }
            if appPaused {
                resumeWhenActive = player != nil
                return true
            }
            if let player, !seekPending, player.avPlayer.timeControlStatus == .paused,
               !VideoPlayerPool.isFinished(player.avPlayer) {
                applyPlaying(true, byUser: false)
            }
            return true
        }
        // A story page paused over the rail card it took the player from keeps the playback,
        // paused, once the video above lets go: the card must not play the page's player (R-17).
        if !wantsPlaying, holdsPlaybackForPeer {
            pausedByPreemption = false
            return true
        }
        guard wantsPlaying, failure == nil, player != nil || lostPlayer else {
            pausedByPreemption = false
            return false
        }
        pausedByPreemption = false
        if appPaused {
            resumeWhenActive = true
            return true
        }
        applyPlaying(true, byUser: false)
        return true
    }

    // MARK: - DigiaVideoPlayerObserver

    public func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) {
        guard player === self.player else { return }
        if failure == .decoderBusy {
            decoderBusy(player)
            return
        }
        if failure == .network {
            let time = player.avPlayer.currentTime()
            let playhead: Int64? = time.isNumeric && time.seconds > 0 ? Int64(time.seconds * 1_000) : nil
            // No failure (rule 11). A try that fails before it seeks reads 0: keep the position the
            // video stopped at.
            holdForNetwork(at: pendingStartMs ?? playhead)
            return
        }
        fail(.player(failure))
    }

    /// The held player was given a new item (an origin with no size now played from the network,
    /// a decoder-busy replacement): the showing watches it, and the still shows until its own first
    /// frame (rule 9).
    public func videoPlayer(_ player: DigiaVideoPlayer, didResetTo url: URL?) {
        guard player === self.player, failure == nil, let item = player.avPlayer.currentItem else { return }
        // The spinner showing now is the stall's (rule 11): the still shows until the new frame.
        if firstFrameShown, showSpinner { showSpinner = false }
        firstFrameShown = false
        refreshStallSpinner()
        watch(item)
    }

    public func videoPlayerDidEnd(_ player: DigiaVideoPlayer) {
        guard player === self.player else { return }
        syncSound()
        if spec?.loop != true {
            // The end is no pause the interruption made: its end must not play the video again.
            interrupted = false
            releasePlayback()
        }
        onEnded?()
    }

    /// A level written by anyone but a showing (the controls' mute button, AVKit's mute button
    /// writing `isMuted` straight, a surface's own chrome) is the user's choice (rule 10): an unmute
    /// takes the sound as the user's, a mute lets it go.
    public func videoPlayer(_ player: DigiaVideoPlayer, levelChangedVolume volume: Float, muted: Bool) {
        guard player === self.player, !pool.sound.isOwnWrite else { return }
        silencedByOther = false
        syncSound(userAction: true)
    }

    /// The player's native change settled (`DigiaVideoPlayer.hasUnsettledNativeChange`): the claim
    /// held back for it is made now.
    func nativeSettled(_ player: DigiaVideoPlayer) {
        guard player === self.player else { return }
        syncSound()
    }

    /// A play started past the engine (AVKit's play button setting the rate straight) is the
    /// user's, as a tap on the view's own controls is (rule 10): an audible video takes the sound
    /// as the user's. Not on a story page, whose surface drives its play state, nor while the app is
    /// inactive.
    public func videoPlayerPlayedByOther(_ player: DigiaVideoPlayer) {
        guard player === self.player, failure == nil, !appPaused, spec?.priority.isStage1 == false else { return }
        userPlay()
    }

    // MARK: - Sound

    /// Writes the authored level: the volume first, since setting it clears a mute. A showing's own
    /// write, never the user's.
    private func writeLevel(of player: DigiaVideoPlayer?, volume: Float, muted: Bool) {
        pool.sound.ownWrite {
            player?.setVolume(volume)
            player?.setMuted(muted)
        }
    }

    /// Claims the sound when the player is audible and plays, and lets it go when it is not
    /// (rule 10). `userAction`: the change that led here is the user's. `keeping`: the reason the
    /// sound was held for, when it is handed on or taken again after a stall.
    private func syncSound(userAction: Bool = false, keeping held: SoundOwner.Reason? = nil) {
        let audible = failure == nil && stallReleasedReason == nil
            && player.map { $0.isAudible && $0.hasAudioTrack && $0.avPlayer.timeControlStatus != .paused } == true
        guard audible else {
            releaseSound()
            return
        }
        // An owner asked again by the user keeps the sound, now as the user's choice.
        guard !ownsSound || userAction else { return }
        // A native change still settling may be the user's (AVKit's play or unmute, which comes
        // as the user's) or the player's own reported late: no claim until it settles
        // (`nativeSettled`), so the user's is never refused and muted first.
        if !userAction, player?.hasUnsettledNativeChange == true { return }
        let reason: SoundOwner.Reason =
            userAction || userPlayed || held == .user || spec?.priority == .viewerPage ? .user : .authored
        // Another app's audio already plays and no Digia video holds the session (AV-03): a video
        // that starts audible by itself (autoplay, a mount, a story page opened unmuted) does not
        // take the session from it. It plays on, muted, and the view shows the mute; the other
        // app stopping later changes nothing. Only the user's own unmute or play claims the sound.
        if !userAction, !userPlayed, held == nil, !pool.sound.hasOwner, pool.soundSession.isOtherAudioPlaying {
            VideoEngineDebug.log("sound not claimed: another app's audio plays, the video plays muted")
            pool.sound.ownWrite { player?.setMuted(true) }
            onMutedByOther?()
            return
        }
        if pool.sound.claim(soundClaim, reason: reason) {
            ownsSound = true
            silencedByOther = false
            userPlayed = false
        } else {
            silencePlayer()
            onMutedByOther?()
        }
    }

    /// Lets go of the sound. `handingOver`: this showing gives its player up (close, a failure,
    /// decoder busy). Another showing of that player that still plays it audibly takes the sound
    /// first, for the reason it was held for, so it never goes free for another video to take.
    private func releaseSound(handingOver: Bool = false) {
        guard ownsSound else { return }
        if handingOver, let player, let held = pool.sound.heldReason {
            for case let other as VideoShowing in player.liveObservers where other !== self && other.player === player {
                other.syncSound(keeping: held)
                if !ownsSound { return }
            }
        }
        ownsSound = false
        pool.sound.release(soundClaim)
    }

    /// The video that took this one's sound, or was refused to it, let go (rule 10): a player the
    /// engine muted while it still plays gets its sound back and owns it, as nothing else asked.
    private func soundReturned() -> Bool {
        guard silencedByOther, failure == nil, stallReleasedReason == nil, let player, player.hasAudioTrack,
              player.avPlayer.timeControlStatus != .paused else { return false }
        silencedByOther = false
        ownsSound = true
        pool.sound.ownWrite { player.setMuted(false) }
        return true
    }

    /// Another app's audio interrupted the session, and the system paused the player (#2): an
    /// audible video that was playing goes on playing, muted, as feed videos do beside music. It
    /// lets the sound go first, so the session mixes again before it plays, and the view shows the
    /// mute, so the user's unmute takes the sound back. Internal for a test.
    func interruptionBegan() {
        // A video preempted by a later one (Scenario 3B) is paused and plays no sound: nothing to
        // mute or report, as `interruptionEnded` has nothing to resume for it.
        // Nor one whose player another showing of it drives (a rail card under its story page):
        // that showing answers the interruption for the player (R-17).
        guard let player, failure == nil, !appPaused, !pausedByPreemption, !playerDrivenByAnother else { return }
        let pausedJustNow = playingPausedAt.map { Date().timeIntervalSince($0) < 1 } ?? false
        guard wantsPlaying || pausedJustNow else { return }
        // Until it ends, a pause the system makes is not the user's (R-18).
        interrupted = true
        // A muted (or silent) video the system paused (AV-05, Scenario 1, e.g. under a host's
        // non-mixable `.playback`): it goes on playing, still muted; there is no sound to let go
        // and no mute to report.
        guard player.isAudible, player.hasAudioTrack else {
            applyPlaying(true, byUser: false)
            return
        }
        // Another app's audio plays now: the video this one silenced stays silent rather than sound over it.
        pool.sound.forgetDisplaced()
        pool.sound.ownWrite { player.setMuted(true) }
        syncSound()
        onMutedByOther?()
        applyPlaying(true, byUser: false)
    }

    /// The interruption ended, with or without resume (AV-04, Scenario 1): the sound does not come
    /// back. The video stays muted, the session stays ambient, and the view's mute icon, set by
    /// `onMutedByOther` when it began, stays true; only the user's unmute takes the sound back. A
    /// video the system paused meanwhile (a hard interruption, or a host's non-mixable `.playback`,
    /// re-pausing it after `interruptionBegan` played it on) plays on now, still muted (R-18).
    /// Internal for a test.
    func interruptionEnded(shouldResume: Bool) {
        guard interrupted else { return }
        interrupted = false
        guard wantsPlaying, player != nil, failure == nil, !appPaused, !pausedByPreemption,
              !playerDrivenByAnother else { return }
        applyPlaying(true, byUser: false)
    }

    /// Another claimant took the sound: this showing's player goes quiet, unless the new owner holds
    /// this very player (a story's next page, a replay, a rail card's handover): the sound goes on
    /// there, so nothing here is muted or reported.
    private func soundTaken(by newOwner: SoundClaimant) {
        ownsSound = false
        // A showing that closed has nothing to mute and no surface to tell.
        guard spec != nil, let player else { return }
        if (newOwner as? SoundClaim)?.showing?.player === player { return }
        silencePlayer()
        onMutedByOther?()
    }

    /// The player's `timeControlStatus` changed (`stalled`: it is waiting to play; `stalledForData`:
    /// that wait is for data, which `stalled` stands for when not given). Internal for a test. A
    /// stall that lasts `stallReleaseDelay` gives the sound back; a shorter one keeps it. One that
    /// lasts `stallSpinnerDelay` shows the spinner (rule 11).
    func timeControlChanged(stalled: Bool, stalledForData: Bool? = nil) {
        dataStall = stalledForData ?? stalled
        refreshStallSpinner()
        stallTask?.cancel()
        stallTask = nil
        if let reason = stallReleasedReason, !stalled {
            // It plays on: it takes the sound again, for the reason it gave it up with.
            stallReleasedReason = nil
            syncSound(keeping: reason)
            return
        }
        syncSound()
        guard stalled, ownsSound else { return }
        let delay = stallReleaseDelay
        stallTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.stallTimedOut()
        }
    }

    private func stallTimedOut() {
        stallTask = nil
        guard ownsSound, let reason = pool.sound.heldReason else { return }
        stallReleasedReason = reason
        releaseSound()
    }

    /// Whether `player` waits for data it does not have, not for something else (no item, an
    /// interstitial, coordinated playback).
    private static func isWaitingForData(_ player: AVPlayer) -> Bool {
        guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return false }
        return player.reasonForWaitingToPlay == .toMinimizeStalls
            || player.reasonForWaitingToPlay == .evaluatingBufferingRate
    }

    /// Whether the video waits for data (past its first frame) or for the network (at any time)
    /// and means to play (rule 11). Before the first frame a wait for data is the still's business.
    private var isStalled: Bool {
        failure == nil && player != nil && !appPaused && ((firstFrameShown && dataStall) || (networkStall && wantsPlaying))
    }

    /// Raises the spinner once a stall has lasted `stallSpinnerDelay`, and takes it down when the
    /// stall is over (rule 11). Before the first frame the spinner is `spinnerTask`'s, and with a
    /// still the stall's alone.
    private func refreshStallSpinner() {
        guard isStalled else {
            stallSpinnerTask?.cancel()
            stallSpinnerTask = nil
            // Past the first frame, or with a still before it, the only spinner is the stall's.
            if firstFrameShown || spec?.hasStill == true, showSpinner { showSpinner = false }
            return
        }
        guard stallSpinnerTask == nil, !showSpinner else { return }
        let delay = stallSpinnerDelay
        stallSpinnerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.stallSpinnerTask = nil
            if self.isStalled { self.showSpinner = true }
        }
    }

    /// The player is let go: no stall or user play carries over to the next one.
    private func forgetPlayState() {
        stallTask?.cancel()
        stallTask = nil
        dataStall = false
        stallReleasedReason = nil
        userPlayed = false
    }

    /// Mutes the held player as the showing's own write. Not when another showing of the same
    /// player owns the sound (a rail card and the story page that took its player over): muting
    /// would silence that owner.
    private func silencePlayer() {
        guard let player else { return }
        if let owner = pool.sound.currentOwner as? SoundClaim, let other = owner.showing,
           other !== self, other.player === player { return }
        if player.isAudible { silencedByOther = true }
        pool.sound.ownWrite { player.setMuted(true) }
    }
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
    guard playing, let url, let held = pool.heldPlayer(for: key) else { return nil }
    let player = pool.borrow(key: key, url: url, priority: .onScreen)
    guard player === held else {
        // Not the card's player any more (re-pointed): nothing to hand over.
        pool.giveBack(key: key, player: player, priority: .onScreen)
        return nil
    }
    return StoryHandover(key: key, player: player, pool: pool)
}

/// The deinit safety net of `VideoShowing`'s pool hold, shared by every surface that shows video
/// (stories, floaters, PiP, canvas video, reels). The showing is main-actor and its `deinit` is not.
/// Released on the main thread (the normal case: SwiftUI drops its view model there) the hold goes
/// back at once, so it cannot be the NEW holder's hold by the time it is given back. Released
/// elsewhere, the give-back hops to the main actor carrying only the pool and the lease facts,
/// never the showing, and is dropped when the key's hold was re-pointed meanwhile (`epoch`).
/// Idempotent: `disarm()` (every normal give-back) makes it a no-op, and the pool ignores a stale
/// `giveBack` / `discard`.
///
/// `@unchecked Sendable`: `priority`, `armed` and `player` are only written on the main actor, in
/// step with the showing's lease, and the showing is the only owner when this is released.
private final class LeaseGuard: @unchecked Sendable {
    private let pool: VideoPlayerPool
    private let key: String
    private let own: Bool
    private let eviction: UUID
    private let epoch: UInt64?
    private var priority: PoolPriority
    private var armed = true
    /// The player this lease was granted; set once the borrow has it. Weak: the pool owns it.
    weak var player: DigiaVideoPlayer?

    @MainActor
    init(pool: VideoPlayerPool, lease: (key: String, priority: PoolPriority, eviction: UUID, own: Bool)) {
        self.pool = pool
        key = lease.key
        priority = lease.priority
        eviction = lease.eviction
        own = lease.own
        epoch = pool.holdEpoch(for: lease.key)
    }

    func update(priority: PoolPriority) { self.priority = priority }
    func disarm() { armed = false }

    deinit {
        guard armed else { return }
        let (pool, key, priority, eviction, own, epoch, held) = (pool, key, priority, eviction, own, epoch, player)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                Self.giveBack(pool, key, priority, eviction, own, epoch, held)
            }
        } else {
            Task { @MainActor in Self.giveBack(pool, key, priority, eviction, own, epoch, held) }
        }
    }

    @MainActor
    private static func giveBack(
        _ pool: VideoPlayerPool, _ key: String, _ priority: PoolPriority, _ eviction: UUID, _ own: Bool,
        _ epoch: UInt64?, _ held: DigiaVideoPlayer?
    ) {
        pool.removeEvictionObserver(eviction, for: key)
        // A re-point since (another holder took the key at a new URL) ended this hold already.
        guard let player = held, pool.holdEpoch(for: key) == epoch else { return }
        if own {
            player.pause()
            pool.discard(key: key, player: player)
        } else {
            pool.giveBack(key: key, player: player, priority: priority)
        }
    }
}
