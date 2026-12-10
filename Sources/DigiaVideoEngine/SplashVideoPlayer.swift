import AVFoundation
import Foundation

/// Never touches `AVAudioSession`; the host owns the session.
@MainActor
public final class SplashVideoPlayer {
    public var onFailed: ((VideoFailure) -> Void)?

    public let videoPlayer: DigiaVideoPlayer
    private let relay = Relay()

    public init() {
        videoPlayer = DigiaVideoPlayer(player: AVPlayer())
        relay.owner = self
        videoPlayer.add(observer: relay)
    }

    /// Call before `play(url:)`, or the first frame is missed.
    public func makeLayer() -> AVPlayerLayer { videoPlayer.makeLayer() }

    /// With `loop`, the clip restarts from the start each time it ends and never reports an end.
    public func play(url: URL, loop: Bool = false) {
        videoPlayer.setURL(url)
        videoPlayer.setMuted(true)
        videoPlayer.setLooping(loop)
        videoPlayer.play()
    }

    public func release() {
        videoPlayer.release()
        onFailed = nil
    }

    @MainActor
    private final class Relay: DigiaVideoPlayerObserver {
        weak var owner: SplashVideoPlayer?

        func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) {
            owner?.onFailed?(failure)
        }
    }
}
