import AVFoundation
import Foundation
import QuartzCore

/// What a `DigiaVideoPlayer` tells its observers. Every call is on the main thread, and only for
/// the item the player has now: a late event from an item it let go is dropped.
@MainActor
public protocol DigiaVideoPlayerObserver: AnyObject {
    /// The item's first frame can be drawn. Sent once per item per output, and again after a
    /// reset: each layer attached in `.layer` (and each view reported through
    /// `noteReadyForDisplay(of:item:)`) sends its own when it shows its first pixels, so a
    /// remounted or joined view gets one on the same item. `.pixelBuffers` has one output.
    ///
    /// - `.layer`: the layer draws the frame turned already, so `width` and `height` are the
    ///   displayed size and `rotation` is 0.
    /// - `.pixelBuffers`: the buffers come out unturned, so `width` and `height` are the size
    ///   before rotation and `rotation` (0, 90, 180 or 270 degrees) is for the drawer to apply.
    func videoPlayer(_ player: DigiaVideoPlayer, firstFrameWidth width: Double, height: Double, rotation: Int, durationMs: Int64?)
    /// Playing or not, from `timeControlStatus`: a stall still counts as playing. Only changes.
    func videoPlayer(_ player: DigiaVideoPlayer, isPlaying: Bool)
    func videoPlayer(_ player: DigiaVideoPlayer, isBuffering: Bool)
    /// The item played to its end without looping; the player is paused there.
    func videoPlayerDidEnd(_ player: DigiaVideoPlayer)
    /// The item failed; `error` is AVFoundation's, for a message.
    func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?)
    /// The player was given another item (by the pool or `replace(item:)`) and is left as a new
    /// one: paused, volume 1, unmuted, no loop, speed 1, first frame armed again.
    func videoPlayer(_ player: DigiaVideoPlayer, didResetTo url: URL?)
    /// `setVolume` or `setMuted` was called, by anyone, or `avPlayer.isMuted` or `volume` was
    /// written straight (AVKit's controls), with the level the player has now. A straight write is
    /// sent once it has lasted `externalSettleDelay`. Not sent for the reset that comes with a new
    /// item (that one is `didResetTo`).
    func videoPlayer(_ player: DigiaVideoPlayer, levelChangedVolume volume: Float, muted: Bool)
    /// `avPlayer` was started from a stop by anyone but the player (AVKit's play button sets its
    /// rate straight), sent once it has lasted `externalSettleDelay`. Never sent for `play()`, a
    /// loop restart, a speed change or a stall.
    func videoPlayerPlayedByOther(_ player: DigiaVideoPlayer)
}

public extension DigiaVideoPlayerObserver {
    func videoPlayer(_ player: DigiaVideoPlayer, firstFrameWidth width: Double, height: Double, rotation: Int, durationMs: Int64?) {}
    func videoPlayer(_ player: DigiaVideoPlayer, isPlaying: Bool) {}
    func videoPlayer(_ player: DigiaVideoPlayer, isBuffering: Bool) {}
    func videoPlayerDidEnd(_ player: DigiaVideoPlayer) {}
    func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) {}
    func videoPlayer(_ player: DigiaVideoPlayer, didResetTo url: URL?) {}
    func videoPlayer(_ player: DigiaVideoPlayer, levelChangedVolume volume: Float, muted: Bool) {}
    func videoPlayerPlayedByOther(_ player: DigiaVideoPlayer) {}
}

/// One engine player: an `AVPlayer` with its commands, reads and events, and two ways to draw
/// it. It knows nothing about SwiftUI or Flutter.
///
/// - `.layer`: `makeLayer()` gives an `AVPlayerLayer`; the native core draws with it.
/// - `.pixelBuffers`: the player owns an `AVPlayerItemVideoOutput` and a display link that copies
///   each new frame; `latestBuffer()` (any thread) reads the last one and `onNewFrame` says one
///   arrived. The Flutter plugin's texture draws with it. The pacing follows
///   `video_player_avfoundation` (BSD, the Flutter Authors): the link runs only while a new frame
///   can come, and pauses while paused with a frame shown.
///
/// The pool creates one per native player and they live and die together. When the pool (or
/// anyone) gives the `AVPlayer` another item, the player adopts it inline on the main thread and
/// resets (`videoPlayer(_:didResetTo:)`). Main thread only.
@MainActor
public final class DigiaVideoPlayer {
    public enum Output: Sendable {
        case layer
        case pixelBuffers
    }

    /// The native player. Prefer the methods: they keep the play intent, loop and speed.
    public let avPlayer: AVPlayer
    /// `.pixelBuffers` only: a new frame is ready for `latestBuffer()`. Main thread.
    public var onNewFrame: (() -> Void)?
    public var output: Output = .layer {
        didSet { if output != oldValue { applyOutput() } }
    }

    private let frames = FrameBox()
    private var videoOutput: AVPlayerItemVideoOutput?
    /// Main-runloop confined in practice (every access is on the main actor); marked
    /// `nonisolated(unsafe)` only so the nonisolated `deinit` safety net can stop it.
    private nonisolated(unsafe) var displayLink: CADisplayLink?
    /// The `.layer` outputs (attached layers and reported views), each with its own first frame.
    private var outputs: [OutputEntry] = []
    /// Held weakly: several holders can observe one player at once (a floater and its joined
    /// view).
    private var observers: [WeakObserver] = []
    /// Gets this player's events for as long as the player lives: unlike an observer, the pool's
    /// last give-back does not remove it, only `release()` does. For a drawer that lives as long as
    /// its player (the Flutter texture), so a re-point made while nobody holds the player still
    /// reaches it as a reset. Weak.
    public weak var owner: DigiaVideoPlayerObserver?
    private var observations: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var itemObservation: NSKeyValueObservation?
    /// `isMuted`, `volume` and `rate` of the native player, so a level or a start written past the
    /// player's methods (AVKit's controls) reaches the observers too.
    private var nativeObservations: [NSKeyValueObservation] = []
    /// The player writes the native state itself: its own KVO change is not someone else's.
    private var writingOwn = false
    /// The native state the player last wrote, or took as someone else's. AVPlayer reports writes
    /// made while it starts again some 20 ms later, its getters passing through the values written
    /// before, so only a difference from this that lasts `externalSettleDelay` is someone else's.
    private var own = NativeState(volume: 1, muted: false, playing: false)
    /// Waits for a native change the player did not write to settle (`nativeChanged`).
    private var externalCheck: Task<Void, Never>?
    /// How long a native change the player did not write must last to count as someone else's:
    /// AVPlayer's late reports of the player's own writes come within a few tens of ms.
    nonisolated static let externalSettleDelay: TimeInterval = 0.15
    /// The item the events and the output are attached to.
    private var attachedItem: AVPlayerItem?
    /// Readable by the engine tests: what `setLooping` last wrote.
    private(set) var looping = false
    /// Readable by the engine tests: the tolerance the last seek gave the AVPlayer, before and after.
    private(set) var lastSeekTolerance = CMTime.zero
    private var wantsPlay = false
    /// The last playing state sent, so only a change is reported.
    private var reportedPlaying = false
    private var speed: Float = 1
    private var ready = false
    private var rotation = 0
    private var rotationKnown = false
    private var bufferSeen = false
    private var firstFrameSent = false
    /// Set when a seek that moved the time completes, until the sought frame is copied, so the
    /// link isn't paused before it arrives.
    private var waitingForFrame = false
    /// Checks, once a second, a player waiting on an origin the cache cannot reach
    /// (`checkOfflineWait`).
    private var offlineWait: Task<Void, Never>?
    /// The current item was failed for an unreachable origin: told once. A try that fails on it
    /// again leaves AVPlayer waiting for its bytes for good, so the pool gives the next borrow a
    /// new item (`VideoPlayerPool.hasFailed`).
    private(set) var offlineFailed = false
    /// Whether a video track can be decoded (`failIfUndecodable`); true when it cannot be asked. A
    /// test replaces it: no fixture is undecodable on every host (the simulator decodes High 4:4:4).
    var isTrackDecodable: @MainActor (AVAssetTrack) async -> Bool = { track in
        (try? await track.load(.isDecodable)) ?? true
    }
    /// The player was given another item since the last `takeReopened()`.
    private var reopened = false
    private var released = false

    /// Wraps `player`, adopting its current item. The pool's `makePlayer` builds one per player.
    public init(player: AVPlayer = AVPlayer()) {
        avPlayer = player
        player.actionAtItemEnd = .none
        adopt(player.currentItem)
        itemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            // Inline on main, so the reset goes out before the call that replaced the item returns.
            onMain { [weak self] in
                guard let self, player === self.avPlayer else { return }
                self.adopt(player.currentItem)
            }
        }
        own = nativeState
        // Inline on main, so the player's own writes are told apart by `writingOwn`.
        let changed: @Sendable (AVPlayer) -> Void = { [weak self] player in
            onMain { [weak self] in
                guard let self, player === self.avPlayer, !self.writingOwn, !self.released else { return }
                self.nativeChanged()
            }
        }
        nativeObservations = [
            player.observe(\.isMuted, options: [.new]) { player, _ in changed(player) },
            player.observe(\.volume, options: [.new]) { player, _ in changed(player) },
            player.observe(\.rate, options: [.new]) { player, _ in changed(player) },
        ]
    }

    /// Writes the native rate as the player's own write.
    private func writeRate(_ body: () -> Void) {
        writeOwn(body)
        own.playing = avPlayer.rate > 0
    }

    /// Writes the native level as the player's own write.
    private func writeLevel(_ body: () -> Void) {
        writeOwn(body)
        own.volume = avPlayer.volume
        own.muted = avPlayer.isMuted
    }

    private func writeOwn(_ body: () -> Void) {
        writingOwn = true
        defer { writingOwn = false }
        body()
    }

    private var nativeState: NativeState {
        NativeState(volume: avPlayer.volume, muted: avPlayer.isMuted, playing: avPlayer.rate > 0)
    }

    /// The native state changed and the player did not write it. Back at `own` it was the player's
    /// own write reported late, and a check still waiting is dropped. Otherwise it is someone
    /// else's once it lasts (`settleExternal`).
    private func nativeChanged() {
        let waited = externalCheck != nil
        externalCheck?.cancel()
        externalCheck = nil
        guard nativeState != own else {
            if waited { notifySettled() }
            return
        }
        let delay = UInt64(Self.externalSettleDelay * 1_000_000_000)
        externalCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled, !self.released else { return }
            self.externalCheck = nil
            self.settleExternal()
        }
    }

    /// Takes a lasting native change as someone else's: a new level is told
    /// (`levelChangedVolume`), and so is a start (`videoPlayerPlayedByOther`). A stop is only taken.
    private func settleExternal() {
        let was = own, now = nativeState
        own = now
        if now.volume != was.volume || now.muted != was.muted { notifyLevel() }
        if now.playing, !was.playing { notify { $0.videoPlayerPlayedByOther(self) } }
        notifySettled()
    }

    /// A native change the player did not write is waiting to settle: what it means (someone
    /// else's, or the player's own reported late) is not known yet.
    var hasUnsettledNativeChange: Bool { externalCheck != nil }

    /// The showings of this player look at it again: a claim they held back while a native change
    /// settled (`hasUnsettledNativeChange`) is made now.
    private func notifySettled() {
        notify { ($0 as? VideoShowing)?.nativeSettled(self) }
    }

    // MARK: - Observers

    /// `observer` gets this player's events until it is removed or the player is given back for
    /// good or released. Adding one already added does nothing.
    public func add(observer: DigiaVideoPlayerObserver) {
        observers.removeAll { $0.value == nil }
        guard !released, !observers.contains(where: { $0.value === observer }) else { return }
        observers.append(WeakObserver(value: observer))
    }

    /// A holder that gives the player back while others still hold it removes itself.
    public func remove(observer: DigiaVideoPlayerObserver) {
        observers.removeAll { $0.value == nil || $0.value === observer }
    }

    /// The pool calls it when the last hold lets go, so a holder that gave the player back never
    /// gets the next holder's events. The `owner` stays.
    func removeAllObservers() {
        observers.removeAll()
    }

    /// The observers still alive: the holders of this player (a floater and its joined view).
    var liveObservers: [DigiaVideoPlayerObserver] { observers.compactMap(\.value) }

    /// Calls `body` for each observer and the owner, on a copy, so an observer may add or remove
    /// inside it. An owner also added as an observer is called once.
    private func notify(_ body: (DigiaVideoPlayerObserver) -> Void) {
        var targets = observers.compactMap(\.value)
        if let owner, !targets.contains(where: { $0 === owner }) { targets.append(owner) }
        for observer in targets { body(observer) }
    }

    // MARK: - Commands

    /// Opens `url` as a plain item (no range cache) on this same player.
    public func setURL(_ url: URL) {
        replace(item: AVPlayerItem(url: url))
    }

    /// Opens `item` on this same player; it resets as a re-point does.
    public func replace(item: AVPlayerItem?) {
        guard !released else { return }
        // AVFoundation never cancels the outgoing item's requests, so without this the range
        // cache would keep downloading a file nothing reads anymore (as in `releaseItem`).
        if let old = avPlayer.currentItem {
            ((old.asset as? AVURLAsset)?.resourceLoader.delegate as? MediaResourceLoader)?.cancelLoading(for: old)
        }
        avPlayer.replaceCurrentItem(with: item)
        // KVO adopts it inline on main; this covers a call that raced it.
        adopt(avPlayer.currentItem)
    }

    public func play() {
        wantsPlay = true
        applyPlayState()
    }

    public func pause() {
        wantsPlay = false
        applyPlayState()
    }

    /// How far a loose seek (`seek(toMillis:exact:)` with `exact` false) may land from the target, before
    /// and after it: about half a second, what a drag needs to land on a nearby sync frame.
    public static let looseSeekTolerance = CMTime(value: 500, timescale: 1_000)

    /// Seeks to the frame at `ms`, exactly.
    public func seek(toMillis ms: Int64) {
        seek(toMillis: ms, exact: true)
    }

    /// Seeks to `ms`. `exact` lands on that frame (a release, a start position); false may land up to
    /// `looseSeekTolerance` either side, which is much cheaper to decode while a finger drags a scrubber.
    public func seek(toMillis ms: Int64, exact: Bool) {
        guard !released else { return }
        let target = max(0, ms)
        let previous = avPlayer.currentTime()
        // A zero-tolerance seek to the very end never completes (flutter/flutter#124475), so
        // allow 1 ms there, as video_player_avfoundation does.
        let tolerance = !exact ? Self.looseSeekTolerance
            : target >= (durationMs ?? .max) ? CMTime(value: 1, timescale: 1_000) : .zero
        lastSeekTolerance = tolerance
        avPlayer.seek(
            to: CMTime(value: target, timescale: 1_000), toleranceBefore: tolerance, toleranceAfter: tolerance
        ) { [weak self] _ in
            onMain { [weak self] in
                guard let self, !self.released else { return }
                // Expect a new frame only when the time moved: a seek to the time already shown
                // brings no new buffer, and waiting for one would keep the link on while paused.
                guard CMTimeCompare(self.avPlayer.currentTime(), previous) != 0 else { return }
                self.waitingForFrame = true
                self.displayLink?.isPaused = false
            }
        }
    }

    /// Clamped to 0...1. Clears an explicit mute, as on Android: the story plan mutes the
    /// neighbours it keeps ready, and the Flutter channel unmutes them with a volume. Tells the
    /// observers the new level (`levelChangedVolume`).
    public func setVolume(_ volume: Float) {
        writeLevel {
            avPlayer.isMuted = false
            avPlayer.volume = min(1, max(0, volume))
        }
        notifyLevel()
    }

    /// Tells the observers the new level (`levelChangedVolume`). So does a level written straight
    /// on `avPlayer` by anyone else (AVKit's mute button).
    public func setMuted(_ muted: Bool) {
        writeLevel { avPlayer.isMuted = muted }
        notifyLevel()
    }

    private func notifyLevel() {
        notify { $0.videoPlayer(self, levelChangedVolume: avPlayer.volume, muted: avPlayer.isMuted) }
    }

    public func setLooping(_ looping: Bool) {
        self.looping = looping
    }

    /// Ignored unless above 0.
    public func setSpeed(_ speed: Float) {
        guard speed > 0 else { return }
        self.speed = speed
        if wantsPlay, ready { writeRate { avPlayer.rate = speed } }
    }

    /// A new layer drawing this player, for `.layer`; see `attach(layer:)`.
    public func makeLayer() -> AVPlayerLayer {
        let layer = AVPlayerLayer()
        attach(layer: layer)
        return layer
    }

    /// Draws this player in `layer` (for example a view's own backing layer, which animates with
    /// the view), for `.layer`. The layer is held weakly; it sends its own first frame once per
    /// item when it becomes ready for display. Attaching a layer already attached sends nothing new.
    /// A layer later given another player is left alone.
    public func attach(layer: AVPlayerLayer) {
        guard !released else { return }
        if layer.player !== avPlayer { layer.player = avPlayer }
        outputs.removeAll { $0.object == nil }
        guard !outputs.contains(where: { $0.object === layer }) else { return }
        let id = ObjectIdentifier(layer)
        let entry = OutputEntry(object: layer)
        entry.observation = layer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            // The item the layer was ready for, read now: the hop to main can land after a
            // re-point, and a readiness change for the old item must not count for the new one.
            let itemID = layer.player?.currentItem.map(ObjectIdentifier.init)
            onMain { [weak self] in
                self?.layerBecameReady(id, itemID: itemID)
            }
        }
        outputs.append(entry)
        layerBecameReady(id, itemID: avPlayer.currentItem.map(ObjectIdentifier.init))
    }

    /// Counts a readiness change of the layer `id` only if it was for the item attached now, and
    /// the layer still draws this player and is still ready. Internal for a test.
    func layerBecameReady(_ id: ObjectIdentifier, itemID: ObjectIdentifier?) {
        guard let item = attachedItem, itemID == ObjectIdentifier(item), avPlayer.currentItem === item,
              let entry = outputs.first(where: { $0.object.map(ObjectIdentifier.init) == id }),
              let layer = entry.object as? AVPlayerLayer,
              layer.player === avPlayer, layer.isReadyForDisplay else { return }
        sendLayerFirstFrame(for: entry)
    }

    /// `.layer`: a view that draws this player by itself (the native controls'
    /// `AVPlayerViewController`) shows `item`'s first pixels. It sends that view's own first frame,
    /// once per item; a report for an item the player no longer has is dropped. `view` is held
    /// weakly.
    public func noteReadyForDisplay(of view: AnyObject, item: AVPlayerItem?) {
        guard !released, let item, item === attachedItem, item === avPlayer.currentItem else { return }
        outputs.removeAll { $0.object == nil }
        let entry = outputs.first { $0.object === view } ?? {
            let entry = OutputEntry(object: view)
            outputs.append(entry)
            return entry
        }()
        sendLayerFirstFrame(for: entry)
    }

    /// `.pixelBuffers`: the last frame copied, or nil before the first. Any thread.
    public nonisolated func latestBuffer() -> CVPixelBuffer? { frames.get() }

    /// Whether the player was given another item since the last call.
    public func takeReopened() -> Bool {
        defer { reopened = false }
        return reopened
    }

    /// Stops the output and the events and empties the player. The pool calls it when it destroys
    /// the player; a borrower gives the player back instead. Later commands do nothing.
    public func release() {
        guard !released else { return }
        released = true
        displayLink?.invalidate()
        displayLink = nil
        offlineWait?.cancel()
        offlineWait = nil
        itemObservation = nil
        nativeObservations = []
        externalCheck?.cancel()
        externalCheck = nil
        detachItem()
        // A layer a view still shows (a SwiftUI host not updated yet) must not keep the destroyed player alive.
        for layer in outputs.compactMap({ $0.object as? AVPlayerLayer }) where layer.player === avPlayer { layer.player = nil }
        outputs.removeAll()
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        onNewFrame = nil
        observers.removeAll()
        owner = nil
    }

    /// Safety net for a `.pixelBuffers` player dropped without `release()`: without this its
    /// display link would keep firing on the main thread forever. `release()` stays the normal
    /// path; this only covers a teardown that bypassed it.
    deinit {
        displayLink?.invalidate()
    }

    // MARK: - Reads

    public var positionMs: Int64 { Self.millis(avPlayer.currentTime()) ?? 0 }

    public var durationMs: Int64? { avPlayer.currentItem.flatMap { Self.millis($0.duration) } }

    /// The item's loaded ranges as flat [startMs, endMs, …].
    public var bufferedRangesMs: [Int64] {
        guard let ranges = avPlayer.currentItem?.loadedTimeRanges else { return [] }
        return ranges.flatMap { value -> [Int64] in
            let range = value.timeRangeValue
            let start = CMTimeGetSeconds(range.start)
            let end = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
            guard start.isFinite, end.isFinite else { return [] }
            return [Int64(start * 1_000), Int64(end * 1_000)]
        }
    }

    /// Playing or waiting to play, as `videoPlayer(_:isPlaying:)` reports it.
    public var isPlaying: Bool { avPlayer.timeControlStatus != .paused }

    /// Not muted and above volume 0: it makes sound whenever it plays (if its item has any sound,
    /// `hasAudioTrack`).
    public var isAudible: Bool { !avPlayer.isMuted && avPlayer.volume > 0 }

    /// The current item has an enabled audio track. False until the item is ready, since its
    /// tracks are not known before: a video that cannot make sound must not take it.
    public var hasAudioTrack: Bool {
        avPlayer.currentItem?.tracks.contains { $0.isEnabled && $0.assetTrack?.mediaType == .audio } ?? false
    }

    // MARK: - Test seams

    /// `.pixelBuffers`: whether the display link is copying frames now.
    var displayLinkRunning: Bool { displayLink.map { !$0.isPaused } ?? false }

    // MARK: - Items

    /// The player was given `item` (or let its item go): it is left as a new one and, for an item,
    /// the observers are told.
    func adopt(_ item: AVPlayerItem?) {
        guard !released, item !== attachedItem else { return }
        detachItem()
        resetState()
        guard let item else { return }
        attachedItem = item
        if output == .pixelBuffers { attachOutput(to: item) }
        observe(item)
        // A layer stays ready with the old item's frame: re-attaching the player starts its
        // readiness over, so the new item gets its own first frame (the core did this per item).
        // Kept for older iOS: on iOS 26.5 the layer starts over by itself, so no test shows it.
        // A layer since given another player is left alone.
        for layer in outputs.compactMap({ $0.object as? AVPlayerLayer }) where layer.player === avPlayer {
            layer.player = nil
            layer.player = avPlayer
        }
        reopened = true
        notify { $0.videoPlayer(self, didResetTo: (item.asset as? AVURLAsset)?.url) }
        displayLink?.isPaused = false
    }

    private func resetState() {
        externalCheck?.cancel()
        externalCheck = nil
        writeRate { avPlayer.pause() }
        writeLevel {
            avPlayer.volume = 1
            avPlayer.isMuted = false
        }
        wantsPlay = false
        reportedPlaying = false
        looping = false
        speed = 1
        ready = false
        rotation = 0
        rotationKnown = false
        bufferSeen = false
        firstFrameSent = false
        for entry in outputs { entry.sent = false }
        waitingForFrame = false
        frames.set(nil)
        offlineWait?.cancel()
        offlineWait = nil
        offlineFailed = false
    }

    private func detachItem() {
        observations.removeAll()
        for observer in [endObserver, failObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        endObserver = nil
        failObserver = nil
        if let videoOutput { attachedItem?.remove(videoOutput) }
        attachedItem = nil
    }

    private func observe(_ item: AVPlayerItem) {
        observations = [
            item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.statusChanged(item) } }
            },
            item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
                let keepingUp = item.isPlaybackLikelyToKeepUp
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.isCurrent(item) else { return }
                        self.notify { $0.videoPlayer(self, isBuffering: !keepingUp) }
                    }
                }
            },
            // From timeControlStatus, not rate: a seek on a paused player moves the rate for a
            // moment. Waiting to play (a stall) still counts as playing.
            avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
                let playing = player.timeControlStatus != .paused
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.isCurrent(item) else { return }
                        self.reportPlaying(playing)
                        self.waitingChanged()
                    }
                }
            },
        ]
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isCurrent(item) else { return }
                if self.looping {
                    self.avPlayer.seek(to: .zero)
                    self.writeRate { self.avPlayer.rate = self.speed }
                } else {
                    self.wantsPlay = false
                    self.writeRate { self.avPlayer.pause() }
                    self.notify { $0.videoPlayerDidEnd(self) }
                }
            }
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, self.isCurrent(item), !self.playDirectIfSizeUnknown(item) else { return }
                self.notify { $0.videoPlayer(self, didFail: videoFailure(of: item, error: error), error: error) }
            }
        }
    }

    /// A failed item that read through the range cache from an origin that gave no size
    /// (`MediaResourceLoader.isSizeUnknown`) is no failure: the player opens the origin directly,
    /// keeping its level, loop, speed and play intent. The observers get the reset of the new item
    /// (and re-watch it), never the failure. A direct item that then fails fails as usual.
    private func playDirectIfSizeUnknown(_ item: AVPlayerItem) -> Bool {
        guard let asset = item.asset as? AVURLAsset, let origin = MediaResourceLoader.originURL(from: asset.url),
              MediaResourceLoader.isSizeUnknown(origin) else { return false }
        let (volume, muted, looping, speed, wantsPlay) = (avPlayer.volume, avPlayer.isMuted, looping, speed, wantsPlay)
        VideoEngineDebug.log("player: \(VideoEngineDebug.describe(origin)) has no size, opened from the network")
        replace(item: AVPlayerItem(url: origin))
        // The level it had, not a new one: the player's own write, so no observer takes it for the
        // user's.
        writeLevel {
            avPlayer.volume = volume
            avPlayer.isMuted = muted
        }
        self.looping = looping
        self.speed = speed
        self.wantsPlay = wantsPlay
        applyPlayState()
        return true
    }

    /// Offline with part of the video cached: AVPlayer keeps retrying the bytes the cache cannot
    /// fetch and waits "to minimize stalls" for good, even with seconds buffered. While it waits on
    /// an origin the cache cannot reach (`MediaResourceLoader.isUnreachable`), it plays what is
    /// buffered once a second of it is ahead, and fails as `.network` when nothing is: the video
    /// fails where the cache ends. Anywhere else waiting is AVPlayer's own business.
    private func waitingChanged() {
        guard avPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate else {
            offlineWait?.cancel()
            offlineWait = nil
            return
        }
        guard offlineWait == nil else { return }
        offlineWait = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.checkOfflineWait() else { return }
            }
        }
    }

    /// One look at a waiting player (`waitingChanged`); false when there is nothing more to watch.
    private func checkOfflineWait() -> Bool {
        guard !released, wantsPlay, !offlineFailed, avPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              let item = attachedItem, item === avPlayer.currentItem else {
            offlineWait = nil
            return false
        }
        guard let asset = item.asset as? AVURLAsset, let origin = MediaResourceLoader.originURL(from: asset.url),
              MediaResourceLoader.isUnreachable(origin) else { return true }
        let now = item.currentTime()
        let ahead = item.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(now) }
            .map { CMTimeRangeGetEnd($0).seconds - now.seconds } ?? 0
        if ahead >= 1 {
            writeRate { avPlayer.playImmediately(atRate: speed) }
            return true
        }
        offlineFailed = true
        offlineWait = nil
        VideoEngineDebug.log("player: \(VideoEngineDebug.describe(origin)) unreachable and nothing buffered ahead, failed as network")
        notify { $0.videoPlayer(self, didFail: .network, error: nil) }
        return false
    }

    /// The events of an item the player let go are dropped.
    private func isCurrent(_ item: AVPlayerItem) -> Bool {
        !released && item === attachedItem && item === avPlayer.currentItem
    }

    func statusChanged(_ item: AVPlayerItem) {
        guard isCurrent(item) else { return }
        switch item.status {
        case .readyToPlay:
            guard !ready else { return }
            ready = true
            if output == .pixelBuffers { loadRotation(item) }
            failIfUndecodable(item)
            sendBufferFirstFrame()
            applyPlayState()
            // Draw the first frame even when nothing plays.
            displayLink?.isPaused = false
        case .failed:
            guard !playDirectIfSizeUnknown(item) else { return }
            notify { $0.videoPlayer(self, didFail: videoFailure(of: item), error: item.error) }
        default:
            break
        }
    }

    private func applyPlayState() {
        guard !released else { return }
        // A pause holds at once, ready or not; a play waits for the item to be ready.
        guard wantsPlay else { return writeRate { avPlayer.pause() } }
        guard ready else { return }
        writeRate { avPlayer.rate = speed }
        displayLink?.isPaused = false
    }

    func reportPlaying(_ playing: Bool) {
        guard playing != reportedPlaying else { return }
        reportedPlaying = playing
        notify { $0.videoPlayer(self, isPlaying: playing) }
    }

    // MARK: - Outputs

    private func applyOutput() {
        guard !released else { return }
        switch output {
        case .pixelBuffers:
            if let attachedItem { attachOutput(to: attachedItem) }
            if displayLink == nil {
                let target = DisplayLinkTarget(self)
                let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.fire))
                target.link = link
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            if ready, !rotationKnown, let attachedItem { loadRotation(attachedItem) }
        case .layer:
            displayLink?.invalidate()
            displayLink = nil
            if let videoOutput { attachedItem?.remove(videoOutput) }
            videoOutput = nil
            frames.set(nil)
        }
    }

    private func attachOutput(to item: AVPlayerItem) {
        let videoOutput = videoOutput ?? AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
        ])
        self.videoOutput = videoOutput
        if !item.outputs.contains(where: { $0 === videoOutput }) { item.add(videoOutput) }
    }

    fileprivate func displayLinkFired() {
        guard !released, let videoOutput else { return }
        let itemTime = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
        if videoOutput.hasNewPixelBuffer(forItemTime: itemTime),
           let buffer = videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
        {
            frameArrived(buffer)
        }
        // A paused player that already shows a frame needs no link until the next seek or play.
        if avPlayer.rate == 0, firstFrameSent, !waitingForFrame { displayLink?.isPaused = true }
    }

    func frameArrived(_ buffer: CVPixelBuffer) {
        frames.set(buffer)
        onNewFrame?()
        bufferSeen = true
        waitingForFrame = false
        sendBufferFirstFrame()
    }

    /// AVFoundation plays the sound of a video track no decoder can read (H.264 High 4:4:4), draws
    /// nothing and fails nothing. `AVAssetTrack.isDecodable` knows: a ready item whose asset has
    /// video tracks and none decodable fails now as `.decode`, once per item. The tracks are loaded
    /// asynchronously, so the main thread never waits; a track that cannot be asked counts as
    /// decodable, so a doubt never fails a video that may play.
    private func failIfUndecodable(_ item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            guard let tracks = try? await item.asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return }
            for track in tracks {
                guard let self else { return }
                if await self.isTrackDecodable(track) { return }
            }
            guard let self, self.isCurrent(item) else { return }
            let error = AVError(.undecodableMediaData, userInfo: [
                NSLocalizedDescriptionKey: "The video's track cannot be decoded on this device: its codec or profile is not supported.",
            ])
            self.notify { $0.videoPlayer(self, didFail: .decode, error: error) }
        }
    }

    /// The frame comes out of the output unturned: the track's transform goes with the first frame.
    private func loadRotation(_ item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            var degrees = 0
            if let track = try? await item.asset.loadTracks(withMediaType: .video).first,
               let transform = try? await track.load(.preferredTransform)
            {
                let angle = Int((atan2(transform.b, transform.a) * 180 / .pi).rounded())
                degrees = (angle % 360 + 360) % 360
            }
            // A player re-pointed meanwhile waits for its new item's rotation.
            guard let self, self.isCurrent(item) else { return }
            self.setRotation(degrees)
        }
    }

    func setRotation(_ degrees: Int) {
        rotation = degrees
        rotationKnown = true
        sendBufferFirstFrame()
    }

    /// `.pixelBuffers`: once the item is ready, a buffer arrived and the rotation is known.
    private func sendBufferFirstFrame() {
        guard output == .pixelBuffers, !firstFrameSent, ready, bufferSeen, rotationKnown,
              let item = attachedItem else { return }
        firstFrameSent = true
        // presentationSize is the displayed size; the buffer is the frame before rotation, so undo
        // an odd quarter turn.
        var size = item.presentationSize
        if rotation % 180 == 90 { size = CGSize(width: size.height, height: size.width) }
        let durationMs = Self.millis(item.duration)
        notify {
            $0.videoPlayer(
                self, firstFrameWidth: Double(size.width), height: Double(size.height), rotation: rotation,
                durationMs: durationMs)
        }
    }

    /// `.layer`: once per item for each output, when it is ready for display.
    private func sendLayerFirstFrame(for entry: OutputEntry) {
        guard output == .layer, !entry.sent, let item = attachedItem else { return }
        entry.sent = true
        firstFrameSent = true
        let size = item.presentationSize
        let durationMs = Self.millis(item.duration)
        notify {
            $0.videoPlayer(
                self, firstFrameWidth: Double(size.width), height: Double(size.height), rotation: 0,
                durationMs: durationMs)
        }
    }

    private static func millis(_ time: CMTime) -> Int64? {
        guard time.isNumeric, time.timescale != 0 else { return nil }
        return time.value * 1_000 / Int64(time.timescale)
    }
}

/// Runs `body` inline when already on main (so a KVO change on main is handled before the call
/// that caused it returns), else on the next main turn.
private func onMain(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(body)
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated(body) }
    }
}

/// The last frame, read by the texture on its own thread.
private final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?

    func get() -> CVPixelBuffer? { lock.withLock { buffer } }
    func set(_ buffer: CVPixelBuffer?) { lock.withLock { self.buffer = buffer } }
}

private struct WeakObserver {
    weak var value: DigiaVideoPlayerObserver?
}

/// A `.layer` output: an attached layer (with its readiness observation) or a reported view.
private final class OutputEntry {
    weak var object: AnyObject?
    var observation: NSKeyValueObservation?
    /// Its first frame was sent for the item attached now.
    var sent = false

    init(object: AnyObject) {
        self.object = object
    }
}

/// `CADisplayLink` retains its target; this weak proxy breaks the cycle.
@MainActor
private final class DisplayLinkTarget: NSObject {
    private weak var player: DigiaVideoPlayer?
    weak var link: CADisplayLink?

    init(_ player: DigiaVideoPlayer) {
        self.player = player
    }

    @objc func fire() {
        // The player went away without `release()`: stop the link so it doesn't fire forever.
        guard let player else {
            link?.invalidate()
            return
        }
        player.displayLinkFired()
    }
}

/// What the player watches of the native player to tell someone else's writes from its own.
private struct NativeState: Equatable {
    var volume: Float
    var muted: Bool
    var playing: Bool
}
