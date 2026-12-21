import AVFoundation
import CoreVideo
import Foundation
import Testing

@testable import DigiaVideoEngine

extension EngineTests {
    @Suite("Video failure rules", .tags(.media, .unit))
    struct VideoFailureTests {
        // Guards the underlying-error walk in `videoCacheHTTPStatus(in:)`: the range cache's 404 reaches
        // the item two levels down, re-wrapped as an OSStatus.
        @Test("a 404 from the range cache, wrapped twice, is an HTTP failure")
        func wrappedCacheStatus() {
            let cache = NSError(domain: MediaResourceLoader.httpStatusErrorDomain, code: 404)
            let status = NSError(domain: NSOSStatusErrorDomain, code: -12848, userInfo: [NSUnderlyingErrorKey: cache])
            let item = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue, userInfo: [NSUnderlyingErrorKey: status])

            #expect(videoFailure(error: item, errorLogStatus: nil) == .http(404))
        }

        // Guards the CoreMedia -12938 line in `videoCacheHTTPStatus(in:)` (moved from the core's R7-03
        // test). The error shapes are the ones a simulator run logged for a stream playlist answered 404
        // and 500 (the error log was empty).
        @Test("a stream playlist's 404 is an HTTP failure and its 5xx is not")
        func streamNotFound() {
            func itemError(_ urlCode: Int, _ coreMediaCode: Int) -> NSError {
                NSError(domain: NSURLErrorDomain, code: urlCode, userInfo: [
                    NSUnderlyingErrorKey: NSError(domain: "CoreMediaErrorDomain", code: coreMediaCode),
                ])
            }
            #expect(videoFailure(error: itemError(-1100, -12938), errorLogStatus: nil) == .http(404))
            #expect(videoFailure(error: itemError(-1008, -16847), errorLogStatus: nil) == .network)
        }

        // Guards the AVError decode list.
        @Test("bytes that do not parse are a decode failure; a server fault is not")
        func decodeList() {
            #expect(videoFailure(error: AVError(.fileFailedToParse), errorLogStatus: nil) == .decode)
            #expect(videoFailure(error: AVError(.failedToLoadMediaData), errorLogStatus: nil) == .network)
        }

        // Guards the decoder-busy case of the AVError list (D2): no free decoder and a media
        // services reset are decoder busy, not a content failure.
        @Test("no free decoder and a media services reset are decoder busy")
        func decoderBusyList() {
            #expect(videoFailure(error: AVError(.decoderTemporarilyUnavailable), errorLogStatus: nil) == .decoderBusy)
            #expect(videoFailure(error: AVError(.mediaServicesWereReset), errorLogStatus: nil) == .decoderBusy)
        }

        // Guards the 4xx range on the error-log status: a stream's 5xx stays unreported.
        @Test("a 5xx in the error log is a network failure, a 4xx is HTTP")
        func errorLogRange() {
            #expect(videoFailure(error: nil, errorLogStatus: 503) == .network)
            #expect(videoFailure(error: nil, errorLogStatus: 410) == .http(410))
        }
    }
}

extension EngineTests {
    @Suite("DigiaVideoPlayer", .tags(.media, .unit))
    @MainActor
    struct DigiaVideoPlayerTests {
        private final class Recorder: DigiaVideoPlayerObserver {
            var firstFrames: [Int] = []
            var playing: [Bool] = []
            var failures: [VideoFailure] = []
            var resets: [URL?] = []

            func videoPlayer(_ player: DigiaVideoPlayer, firstFrameWidth width: Double, height: Double, rotation: Int, durationMs: Int64?) {
                firstFrames.append(rotation)
            }
            func videoPlayer(_ player: DigiaVideoPlayer, isPlaying: Bool) { playing.append(isPlaying) }
            func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) { failures.append(failure) }
            func videoPlayer(_ player: DigiaVideoPlayer, didResetTo url: URL?) { resets.append(url) }
        }

        /// Answers no request, so an item reading through it never loads: its rotation stays unknown
        /// until the test sets it.
        private final class SilentLoader: NSObject, AVAssetResourceLoaderDelegate {
            func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
                true
            }
        }

        private final class StatusItem: AVPlayerItem {
            var fixedStatus: AVPlayerItem.Status = .unknown
            override var status: AVPlayerItem.Status { fixedStatus }
        }

        private let loader = SilentLoader()

        private func item(_ name: String, status: AVPlayerItem.Status = .readyToPlay) -> StatusItem {
            let asset = AVURLAsset(url: URL(string: "digia-silent://test/\(name).mp4")!)
            asset.resourceLoader.setDelegate(loader, queue: .main)
            let item = StatusItem(asset: asset)
            item.fixedStatus = status
            return item
        }

        private func buffer() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer)
            return try #require(buffer)
        }

        /// The item's status KVO arrives on the next main turn.
        private func settle() async {
            _ = await waitUntilEngine(timeout: 0.1) { false }
        }

        // Guards the `exact` branch of the tolerance in `seek(toMillis:exact:)`: a drag seeks loose (half a second
        // either side), a release and the plain `seek(toMillis:)` stay exact, and both share one path.
        @Test("a loose seek gives the AVPlayer half a second of tolerance; the plain seek and an exact one give none")
        func seekToleranceFollowsExact() {
            let player = DigiaVideoPlayer()
            player.replace(item: item("seek"))

            player.seek(toMillis: 3_000)
            #expect(player.lastSeekTolerance == .zero, "the plain seek stays exact")
            player.seek(toMillis: 3_000, exact: false)
            #expect(player.lastSeekTolerance == DigiaVideoPlayer.looseSeekTolerance)
            #expect(player.lastSeekTolerance.seconds == 0.5)
            player.seek(toMillis: 3_000, exact: true)
            #expect(player.lastSeekTolerance == .zero, "a release is exact again")
            player.release()
        }

        // Guards `isCurrent(item)` in `statusChanged`: the old item's failure, arriving after the
        // re-point, is not the new item's.
        @Test("a re-point drops the old item's late failure")
        func repointDropsLateEvent() async {
            let player = DigiaVideoPlayer()
            let recorder = Recorder()
            player.add(observer: recorder)
            let old = item("old", status: .failed)
            player.replace(item: old)
            await settle()
            recorder.failures = []

            player.replace(item: item("new", status: .unknown))
            player.statusChanged(old)

            #expect(recorder.failures.isEmpty)
            #expect(recorder.resets.count == 2)
            player.release()
        }

        // Guards `reportedPlaying = false` in `resetState` (R3-04): the new item's first `playing`
        // goes out even though the old item last reported playing.
        @Test("a re-point resets the reported playing state")
        func repointResetsPlaying() {
            let player = DigiaVideoPlayer()
            let recorder = Recorder()
            player.add(observer: recorder)
            player.replace(item: item("a", status: .unknown))
            player.reportPlaying(true)

            player.replace(item: item("b", status: .unknown))
            player.reportPlaying(true)

            #expect(recorder.playing == [true, true])
            player.release()
        }

        // Guards `ready`, `bufferSeen` and `rotationKnown` in `sendBufferFirstFrame`, and
        // `firstFrameSent` being armed again by a reset.
        @Test("the pixel-buffer first frame waits for the ready item, a buffer and the rotation, once per item")
        func pixelBufferFirstFrame() async throws {
            let player = DigiaVideoPlayer()
            player.output = .pixelBuffers
            let recorder = Recorder()
            player.add(observer: recorder)

            player.replace(item: item("a", status: .unknown))
            await settle()
            player.frameArrived(try buffer())
            player.setRotation(90)
            #expect(recorder.firstFrames.isEmpty, "not before the item is ready")

            player.replace(item: item("b"))
            await settle()
            player.frameArrived(try buffer())
            #expect(recorder.firstFrames.isEmpty, "not before the rotation is known")
            player.setRotation(90)
            #expect(recorder.firstFrames == [90])

            player.replace(item: item("c"))
            await settle()
            player.setRotation(0)
            #expect(recorder.firstFrames == [90], "not before a buffer")
            player.frameArrived(try buffer())
            player.frameArrived(try buffer())
            #expect(recorder.firstFrames == [90, 0], "once per item, again after the reset")
            player.release()
        }

        // Guards the observer list in `add(observer:)` / `remove(observer:)` / `notify` (R1-01): two
        // holders observe one player, and one that left gets nothing.
        @Test("two observers both get an event; a removed one gets none")
        func severalObservers() {
            let player = DigiaVideoPlayer()
            let first = Recorder()
            let second = Recorder()
            player.add(observer: first)
            player.add(observer: second)
            player.replace(item: item("a", status: .unknown))
            #expect(first.resets.count == 1)
            #expect(second.resets.count == 1)

            player.remove(observer: first)
            player.replace(item: item("b", status: .unknown))
            #expect(first.resets.count == 1)
            #expect(second.resets.count == 2)
            player.release()
        }

        // Guards the per-view `sent` flag and the item check in `noteReadyForDisplay(of:item:)`
        // (R1-02): each reported view sends its own first frame once per item, and a report for an
        // item the player let go is dropped.
        @Test("a reported view sends its own first frame once per item; a stale item's is dropped")
        func reportedViewFirstFrame() {
            let player = DigiaVideoPlayer()
            let recorder = Recorder()
            player.add(observer: recorder)
            let a = item("a", status: .unknown)
            player.replace(item: a)
            let controls = NSObject()
            let joined = NSObject()

            player.noteReadyForDisplay(of: controls, item: a)
            player.noteReadyForDisplay(of: controls, item: a)
            #expect(recorder.firstFrames.count == 1)
            player.noteReadyForDisplay(of: joined, item: a)
            #expect(recorder.firstFrames.count == 2)

            let b = item("b", status: .unknown)
            player.replace(item: b)
            player.noteReadyForDisplay(of: controls, item: a)
            #expect(recorder.firstFrames.count == 2, "a's late readiness is not b's first frame")
            player.noteReadyForDisplay(of: controls, item: b)
            #expect(recorder.firstFrames.count == 3)
            player.release()
        }

        // PLR-15
        // Guards `avPlayer.isMuted = false` in `setVolume`: setting a level clears an explicit mute, since
        // `VideoShowing` sets the volume first and the mute after, and the plan unmutes neighbours with it.
        @Test("setVolume clears an explicit mute")
        func setVolumeClearsAnExplicitMute() {
            let player = DigiaVideoPlayer()
            player.setMuted(true)
            #expect(player.avPlayer.isMuted)

            player.setVolume(0.7)

            #expect(!player.avPlayer.isMuted)
            #expect(player.avPlayer.volume == 0.7)
            player.release()
        }

        private final class LevelRecorder: DigiaVideoPlayerObserver {
            var levels: [String] = []
            func videoPlayer(_ player: DigiaVideoPlayer, levelChangedVolume volume: Float, muted: Bool) {
                levels.append("\(volume)/\(muted)")
            }
        }

        // Fails if: `notifyLevel()` is dropped from `setVolume` or `setMuted`, or a new item's reset
        // (`resetState` in `adopt`) starts telling the observers a level: `VideoShowing` takes every level
        // it did not write for the user's choice, and a reset is nobody's.
        @Test("setVolume and setMuted tell the observers the level; a new item's reset does not")
        func levelChangesAreReported() {
            let player = DigiaVideoPlayer()
            let recorder = LevelRecorder()
            player.add(observer: recorder)

            player.setVolume(0.4)
            player.setMuted(true)
            #expect(recorder.levels == ["0.4/false", "0.4/true"])

            player.replace(item: AVPlayerItem(url: URL(string: "https://level.test/a.mp4")!))
            #expect(recorder.levels.count == 2, "the reset to volume 1, unmuted, is not a level change")
            #expect(player.avPlayer.volume == 1 && !player.avPlayer.isMuted)
            player.release()
        }

        // Fails if: `isAudible` loses the volume above 0 or the unmuted condition.
        @Test("a player is audible when it is neither muted nor at volume 0")
        func audibleNeedsLevelAndNoMute() {
            let player = DigiaVideoPlayer()
            #expect(player.isAudible)
            player.setVolume(0)
            #expect(!player.isAudible)
            player.setVolume(0.2)
            #expect(player.isAudible)
            player.setMuted(true)
            #expect(!player.isAudible)
            player.release()
        }

        /// Ready for display when the test says, so a readiness hop can be replayed without real
        /// frames.
        private final class ReadyLayer: AVPlayerLayer {
            var ready = true
            override var isReadyForDisplay: Bool { ready }
        }

        // Guards the `layer.player = nil` loop in `release()`: a view not yet updated keeps its layer, and a
        // layer that still points at the destroyed player keeps its AVPlayer alive.
        @Test("release() detaches the layers it was drawn in, so they no longer point at the destroyed AVPlayer")
        func releaseDetachesLayers() {
            let layer = AVPlayerLayer()
            let player = DigiaVideoPlayer()
            player.attach(layer: layer)
            #expect(layer.player === player.avPlayer)
            player.release()
            // The detach is observable only through the layer: the AVPlayer can outlive the wrapper for
            // a while in-process (AVFoundation holds it), so "the AVPlayer is freed" is not deterministic.
            // A layer still pointing at it is what keeps a destroyed player alive.
            #expect(layer.player == nil)
        }

        // Guards the item check in `layerBecameReady` (R2-04): a readiness change read for the old
        // item, hopping to main after the re-point while the layer is still ready, is not the new
        // item's first frame. On device the re-attach in `adopt` usually hides this, so it is replayed
        // here.
        @Test("a layer readiness change read for the old item is dropped after a re-point")
        func staleLayerReadinessDropped() {
            let player = DigiaVideoPlayer()
            let recorder = Recorder()
            player.add(observer: recorder)
            let a = item("a", status: .unknown)
            player.replace(item: a)
            let layer = ReadyLayer()
            player.attach(layer: layer)
            #expect(recorder.firstFrames.count == 1)

            // Not ready while re-pointed, so the re-attach's own readiness change counts nothing.
            layer.ready = false
            let b = item("b", status: .unknown)
            player.replace(item: b)
            layer.ready = true
            player.layerBecameReady(ObjectIdentifier(layer), itemID: ObjectIdentifier(a))
            #expect(recorder.firstFrames.count == 1, "a's readiness is not b's first frame")
            player.layerBecameReady(ObjectIdentifier(layer), itemID: ObjectIdentifier(b))
            #expect(recorder.firstFrames.count == 2)
            player.release()
        }
    }
}
