import AVFoundation
import Foundation

/// The launch splash's video: one unpooled `DigiaVideoPlayer` that plays a local file once, muted,
/// and holds the last frame. It never touches `AVAudioSession`, so the user's music keeps playing
/// (a muted item does not activate the session). Main thread only.
///
/// Call `makeLayer()` before `play(url:)`, so the first frame is not missed. The layer is clear
/// until the first frame, so what is drawn under it shows until then.
@MainActor
public final class SplashVideoPlayer {
    /// The first frame is on the layer. Once per `play(url:)`.
    public var onFirstFrame: (() -> Void)?
    /// The clip played to its end; the layer keeps showing the last frame.
    public var onEnded: (() -> Void)?
    /// The clip could not be played. The layer stays clear.
    public var onFailed: ((VideoFailure) -> Void)?

    /// The engine player underneath, for a host that draws it by pixel buffers (a Flutter texture)
    /// instead of `makeLayer()`. Set its `output` before `play(url:)`.
    public var videoPlayer: DigiaVideoPlayer { player }

    private let player: DigiaVideoPlayer
    private let relay = Relay()

    public init() {
        player = DigiaVideoPlayer(player: AVPlayer())
        relay.owner = self
        player.add(observer: relay)
    }

    /// The layer the video draws in: no controls, transparent until the first frame. The caller sets `videoGravity`.
    public func makeLayer() -> AVPlayerLayer {
        let layer = player.makeLayer()
        layer.backgroundColor = nil
        return layer
    }

    /// Plays the `file://` file at `url` once, muted. A URL that is not a file URL fails.
    public func play(url: URL) {
        guard url.isFileURL else {
            onFailed?(.decode)
            return
        }
        player.setURL(url)
        player.setMuted(true)
        player.setLooping(false)
        player.play()
    }

    /// Stops and empties the player. Later calls do nothing.
    public func release() {
        player.release()
        onFirstFrame = nil
        onEnded = nil
        onFailed = nil
    }

    @MainActor
    private final class Relay: DigiaVideoPlayerObserver {
        weak var owner: SplashVideoPlayer?

        func videoPlayer(_ player: DigiaVideoPlayer, firstFrameWidth width: Double, height: Double, rotation: Int, durationMs: Int64?) {
            owner?.onFirstFrame?()
        }

        func videoPlayerDidEnd(_ player: DigiaVideoPlayer) {
            owner?.onEnded?()
        }

        func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) {
            owner?.onFailed?(failure)
        }
    }
}
