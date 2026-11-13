import AVFoundation
import Foundation
import QuartzCore

/// What a `DigiaVideoPlayer` tells its observers. Every call is on the main thread, and only for
/// the item the player has now: a late event from an item it let go is dropped.
@MainActor
public protocol DigiaVideoPlayerObserver: AnyObject {
    /// The item's first frame can be drawn. Sent once per item, and again after a reset.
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
}

public extension DigiaVideoPlayerObserver {
    func videoPlayer(_ player: DigiaVideoPlayer, firstFrameWidth width: Double, height: Double, rotation: Int, durationMs: Int64?) {}
    func videoPlayer(_ player: DigiaVideoPlayer, isPlaying: Bool) {}
    func videoPlayer(_ player: DigiaVideoPlayer, isBuffering: Bool) {}
    func videoPlayerDidEnd(_ player: DigiaVideoPlayer) {}
    func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) {}
    func videoPlayer(_ player: DigiaVideoPlayer, didResetTo url: URL?) {}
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
    private var displayLink: CADisplayLink?
    private var layers: [WeakLayer] = []
    /// Held weakly: several holders can observe one player at once (a floater and its joined
    /// view).
    private var observers: [WeakObserver] = []
    private var observations: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var itemObservation: NSKeyValueObservation?
    /// The item the events and the output are attached to.
    private var attachedItem: AVPlayerItem?
    private var looping = false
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
    /// gets the next holder's events.
    public func removeAllObservers() {
        observers.removeAll()
    }

    /// Calls `body` for each observer, on a copy, so an observer may add or remove inside it.
    private func notify(_ body: (DigiaVideoPlayerObserver) -> Void) {
        for observer in observers.compactMap(\.value) { body(observer) }
    }

    // MARK: - Commands

    /// Opens `url` as a plain item (no range cache) on this same player.
    public func setURL(_ url: URL) {
        replace(item: AVPlayerItem(url: url))
    }

    /// Opens `item` on this same player; it resets as a re-point does.
    public func replace(item: AVPlayerItem?) {
        guard !released else { return }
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

    public func seek(toMillis ms: Int64) {
        guard !released else { return }
        let target = max(0, ms)
        let previous = avPlayer.currentTime()
        // A zero-tolerance seek to the very end never completes (flutter/flutter#124475), so
        // allow 1 ms there, as video_player_avfoundation does.
        let tolerance = target >= (durationMs ?? .max) ? CMTime(value: 1, timescale: 1_000) : .zero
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
    /// neighbours it keeps ready, and the Flutter channel unmutes them with a volume.
    public func setVolume(_ volume: Float) {
        avPlayer.isMuted = false
        avPlayer.volume = min(1, max(0, volume))
    }

    public func setMuted(_ muted: Bool) {
        avPlayer.isMuted = muted
    }

    public func setLooping(_ looping: Bool) {
        self.looping = looping
    }

    /// Ignored unless above 0.
    public func setSpeed(_ speed: Float) {
        guard speed > 0 else { return }
        self.speed = speed
        if wantsPlay, ready { avPlayer.rate = speed }
    }

    /// A layer drawing this player, for `.layer`. Each call makes a new one; the first one ready
    /// sends the first frame.
    public func makeLayer() -> AVPlayerLayer {
        let layer = AVPlayerLayer(player: avPlayer)
        layers.removeAll { $0.layer == nil }
        layers.append(WeakLayer(layer: layer, observation: layer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            onMain { [weak self] in
                self?.layerBecameReady()
            }
        }))
        layerBecameReady()
        return layer
    }

    /// A readiness change can hop to main after a re-point: it counts only if a layer is still
    /// ready, for the item attached now.
    private func layerBecameReady() {
        guard let item = attachedItem, layers.contains(where: { entry in
            guard let layer = entry.layer else { return false }
            return layer.isReadyForDisplay && layer.player?.currentItem === item
        }) else { return }
        sendLayerFirstFrame()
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
        itemObservation = nil
        detachItem()
        layers.removeAll()
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        onNewFrame = nil
        observers.removeAll()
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
        for layer in layers.compactMap(\.layer) {
            layer.player = nil
            layer.player = avPlayer
        }
        reopened = true
        notify { $0.videoPlayer(self, didResetTo: (item.asset as? AVURLAsset)?.url) }
        displayLink?.isPaused = false
    }

    private func resetState() {
        avPlayer.pause()
        avPlayer.volume = 1
        avPlayer.isMuted = false
        wantsPlay = false
        reportedPlaying = false
        looping = false
        speed = 1
        ready = false
        rotation = 0
        rotationKnown = false
        bufferSeen = false
        firstFrameSent = false
        waitingForFrame = false
        frames.set(nil)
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
                    self.avPlayer.rate = self.speed
                } else {
                    self.wantsPlay = false
                    self.avPlayer.pause()
                    self.notify { $0.videoPlayerDidEnd(self) }
                }
            }
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, self.isCurrent(item) else { return }
                self.notify { $0.videoPlayer(self, didFail: videoFailure(of: item, error: error), error: error) }
            }
        }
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
            sendBufferFirstFrame()
            applyPlayState()
            // Draw the first frame even when nothing plays.
            displayLink?.isPaused = false
        case .failed:
            notify { $0.videoPlayer(self, didFail: videoFailure(of: item), error: item.error) }
        default:
            break
        }
    }

    private func applyPlayState() {
        guard !released else { return }
        // A pause holds at once, ready or not; a play waits for the item to be ready.
        guard wantsPlay else { return avPlayer.pause() }
        guard ready else { return }
        avPlayer.rate = speed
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
                let link = CADisplayLink(target: DisplayLinkTarget(self), selector: #selector(DisplayLinkTarget.fire))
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

    /// `.layer`: once a layer is ready for display.
    private func sendLayerFirstFrame() {
        guard output == .layer, !firstFrameSent, let item = attachedItem else { return }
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

private struct WeakLayer {
    weak var layer: AVPlayerLayer?
    let observation: NSKeyValueObservation
}

/// `CADisplayLink` retains its target; this weak proxy breaks the cycle.
@MainActor
private final class DisplayLinkTarget: NSObject {
    private weak var player: DigiaVideoPlayer?

    init(_ player: DigiaVideoPlayer) {
        self.player = player
    }

    @objc func fire() {
        player?.displayLinkFired()
    }
}
