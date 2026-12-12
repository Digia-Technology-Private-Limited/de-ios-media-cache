import AVFoundation
import CoreVideo
import Foundation
import Testing
import UIKit

@testable import DigiaVideoEngine

// T9: the engine with real AVPlayers, real frames and the real range cache, on the simulator,
// against a local origin. Each test names the engine line it guards; the pool's rules on bare
// players stay in `VideoPlayerPoolTests`. Timings use tolerances: the simulator is slow.

extension EngineTests {
    @MainActor
    @Suite("DigiaVideoPlayer on device", .tags(.media, .device), .serialized, .enabled(if: testkitAvailable, testkitSkipReason))
    struct DigiaVideoPlayerDeviceTests {
        private func player(_ output: DigiaVideoPlayer.Output) -> DigiaVideoPlayer {
            let player = DigiaVideoPlayer()
            player.output = output
            return player
        }

        /// A pool's player that takes every video track for undecodable (`DigiaVideoPlayer.isTrackDecodable`).
        private let undecodablePlayer: @MainActor (AVPlayerItem) -> DigiaVideoPlayer = { item in
            let player = DigiaVideoPlayer(player: AVPlayer(playerItem: item))
            player.output = .pixelBuffers
            player.isTrackDecodable = { _ in false }
            return player
        }

        // 1a. Guards `sendBufferFirstFrame` and `frameArrived`: real buffers arrive, `onNewFrame`
        // fires, and the first frame carries the movie's size with no rotation.
        @Test("pixel buffers: frames arrive and the first frame has the movie's size")
        func pixelBufferFirstFrame() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.pixelBuffers)
            defer { player.release() }
            let log = EventLog(player)

            player.replace(item: rig.item(rig.movieURL()))
            player.play()

            #expect(await waitForPlayback { !log.firstFrames.isEmpty && log.newFrames >= 3 })
            #expect(log.firstFrames == [.firstFrame(width: 320, height: 240, rotation: 0)])
            let buffer = try #require(player.latestBuffer())
            #expect(CVPixelBufferGetWidth(buffer) == 320)
            #expect(CVPixelBufferGetHeight(buffer) == 240)
        }

        // 1b. Guards the readiness KVO in `makeLayer` and `layerBecameReady`.
        @Test("layer: a hosted layer sends the first frame once ready for display")
        func layerFirstFrame() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.layer)
            defer { player.release() }
            let log = EventLog(player)
            let layer = player.makeLayer()
            let window = hostLayer(layer)
            defer { window.isHidden = true }

            player.replace(item: rig.item(rig.movieURL()))

            #expect(await waitForPlayback { !log.firstFrames.isEmpty })
            #expect(layer.isReadyForDisplay)
            #expect(log.firstFrames == [.firstFrame(width: 320, height: 240, rotation: 0)])
        }

        // 2. Guards `applyPlayState`, `seek(toMillis:)` and the end observer's loop and end branches.
        @Test("play, pause, seek, loop and end")
        func playPauseSeekLoopEnd() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.pixelBuffers)
            defer { player.release() }
            let log = EventLog(player)
            player.replace(item: rig.item(rig.movieURL()))

            player.play()
            #expect(await waitForPlayback { player.positionMs > 500 })
            #expect(log.events.contains(.playing(true)))
            player.pause()
            #expect(await waitForPlayback { log.events.last == .playing(false) })
            let paused = player.positionMs
            _ = await waitUntilEngine(timeout: 0.5) { false }
            #expect(abs(player.positionMs - paused) < 100, "a paused player holds")

            player.seek(toMillis: 5_000)
            #expect(await waitForPlayback { abs(player.positionMs - 5_000) < 300 })

            player.setLooping(true)
            player.seek(toMillis: 11_800)
            player.play()
            #expect(await waitForPlayback { player.positionMs < 3_000 })
            #expect(!log.ended, "a loop restarts, it does not end")

            player.setLooping(false)
            player.seek(toMillis: 11_800)
            #expect(await waitForPlayback { log.ended })
            #expect(!player.isPlaying)
        }

        // 2b. Guards the item filter on the end observer in `DigiaVideoPlayer`: a looping video that ends
        // starts over, and its neighbour, playing the same kind of item, is not restarted with it.
        @Test("a looping player restarts only the item that ended")
        func loopRestartsOnlyTheItemThatEnded() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let ending = player(.pixelBuffers)
            let other = player(.pixelBuffers)
            defer { ending.release(); other.release() }
            for looping in [ending, other] {
                // After `replace(item:)`, which resets loop, speed and play intent for the new item.
                looping.replace(item: rig.item(rig.movieURL()))
                looping.setLooping(true)
                looping.play()
            }
            #expect(await waitForPlayback { ending.positionMs > 300 && other.positionMs > 300 }, "both are playing")
            other.seek(toMillis: 4_000)
            #expect(await waitForPlayback { abs(other.positionMs - 4_000) < 400 })

            ending.seek(toMillis: 11_800)

            // The seek is asynchronous: until it lands the position still reads near 0 and the
            // restart check below would pass without the loop ever running.
            #expect(await waitForPlayback { ending.positionMs > 11_000 }, "the seek landed near the end")
            #expect(await waitForPlayback { ending.positionMs < 2_000 && ending.isPlaying }, "the ended one started over")
            #expect(other.positionMs >= 4_000, "its neighbour carried on from 4 s: \(other.positionMs)")
        }

        // 3a. Guards `isCurrent(item)` and the reset in `adopt` with a real player: after the pool
        // re-points it from a to b, the next first frame is b's (the playhead is near b's start,
        // where a was at 6 s) and no late a event follows the reset.
        @Test("pixel buffers: a re-pointed real player resets, then shows b's first frame")
        func repointPixelBuffers() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2)
            defer { pool.release() }
            let a = rig.movieURL("a.mp4")
            let b = rig.movieURL("b.mp4")
            let player = pool.borrow(key: "k", url: a, priority: .onScreen)
            let log = EventLog(player)
            player.seek(toMillis: 6_000)
            player.play()
            #expect(await waitForPlayback { !log.firstFrames.isEmpty && player.positionMs > 6_000 })

            let again = pool.borrow(key: "k", url: b, priority: .onScreen)
            #expect(again === player, "a re-point keeps the wrapper")
            let resetAt = try #require(log.events.lastIndex(of: .reset("b.mp4")))
            again.play()

            #expect(await waitForPlayback { log.firstFrames.count == 2 })
            let afterReset = log.events[(resetAt + 1)...]
            #expect(afterReset.filter { if case .firstFrame = $0 { true } else { false } }.count == 1)
            #expect(log.failures.isEmpty)
            #expect(try #require(log.firstFramePositionsMs.last) < 3_000, "the first frame is b's, not a's at 6 s")
        }

        // 3b. Guards the `.layer` first-frame re-arm in `resetState` (R1-03, R2-04): b gets its own
        // first frame, and only once b's item is ready and the layer shows it; a readiness change a's
        // item made, landing after the re-point, would arrive before either. The item check in
        // `layerBecameReady` is replayed in `staleLayerReadinessDropped`: here the layer's readiness
        // drops at the re-point, so the re-read of `isReadyForDisplay` already stops a stale hop. The
        // re-attach in `adopt` is kept for older iOS; on iOS 26.5 the layer starts its readiness over
        // for the new item without it, so this test cannot show it.
        @Test("layer: a re-pointed player sends b's own first frame")
        func repointLayer() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.layer)
            defer { player.release() }
            let log = EventLog(player)
            let layer = player.makeLayer()
            let state = FirstFrameState(player, layer: layer)
            let window = hostLayer(layer)
            defer { window.isHidden = true }
            player.replace(item: rig.item(rig.movieURL("a.mp4")))
            player.play()
            #expect(await waitForPlayback { log.firstFrames.count == 1 && player.positionMs > 500 })

            player.replace(item: rig.item(rig.movieURL("b.mp4")))
            let resetAt = try #require(log.events.lastIndex(of: .reset("b.mp4")))
            #expect(log.firstFrames.count == 1, "no early first frame for b")

            #expect(await waitForPlayback { log.firstFrames.count == 2 })
            #expect(log.events.lastIndex { if case .firstFrame = $0 { true } else { false } }! > resetAt)
            #expect(state.atFirstFrame.last == .init(itemReady: true, layerReady: true),
                    "b's first frame came before b's item was ready or the layer showed it")
        }

        // 3c. Guards the per-output `sent` flag in `sendLayerFirstFrame` (R1-02): a second layer on
        // the same item (a remount or a joined view) gets its own first frame, and attaching a layer
        // already attached sends nothing new.
        @Test("layer: a second layer on the same item gets its own first frame, once")
        func secondLayerSameItem() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.layer)
            defer { player.release() }
            let log = EventLog(player)
            let first = player.makeLayer()
            let firstWindow = hostLayer(first)
            defer { firstWindow.isHidden = true }
            player.replace(item: rig.item(rig.movieURL()))
            #expect(await waitForPlayback { log.firstFrames.count == 1 })

            let second = AVPlayerLayer()
            player.attach(layer: second)
            let secondWindow = hostLayer(second)
            defer { secondWindow.isHidden = true }
            #expect(await waitForPlayback { log.firstFrames.count == 2 })
            #expect(second.isReadyForDisplay)

            player.attach(layer: first)
            player.attach(layer: second)
            _ = await waitForPlayback(timeout: 1) { log.firstFrames.count > 2 }
            #expect(log.firstFrames.count == 2, "re-attaching the same layers repeats nothing")
            #expect(log.events.filter { if case .reset = $0 { true } else { false } }.count == 1)
        }

        // 4. Guards the pause in `displayLinkFired` and the restarts in `applyPlayState` and `seek`.
        @Test("the display link pauses while paused with a frame shown, and restarts on play and seek")
        func displayLinkPacing() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.pixelBuffers)
            defer { player.release() }
            let log = EventLog(player)
            player.replace(item: rig.item(rig.movieURL()))

            #expect(await waitForPlayback { !log.firstFrames.isEmpty })
            #expect(await waitForPlayback { !player.displayLinkRunning }, "paused on the first frame")

            player.play()
            #expect(player.displayLinkRunning)
            let frames = log.newFrames
            #expect(await waitForPlayback { log.newFrames > frames + 5 })

            player.pause()
            #expect(await waitForPlayback { !player.displayLinkRunning })

            player.seek(toMillis: 3_000)
            #expect(await waitForPlayback { player.displayLinkRunning || abs(player.positionMs - 3_000) < 300 })
            let beforeSeekFrames = log.newFrames
            #expect(await waitForPlayback { log.newFrames > beforeSeekFrames || !player.displayLinkRunning })
            #expect(await waitForPlayback { !player.displayLinkRunning }, "paused again once the sought frame is shown")
            #expect(abs(player.positionMs - 3_000) < 300)
        }

        // 5. Guards the removed ceiling in `borrow` with real players: four holders, above the pool size
        // and the old ceiling of three, all get a player and deliver frames.
        @Test("with no ceiling every real player above the pool size delivers frames")
        func noCeilingWithRealPlayers() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2)
            defer { pool.release() }
            var logs: [EventLog] = []
            for index in 0..<4 {
                let player = pool.borrow(key: "k\(index)", url: rig.movieURL(), priority: .onScreen)
                logs.append(EventLog(player))
                player.play()
            }

            #expect(await waitForPlayback { logs.allSatisfy { !$0.firstFrames.isEmpty && $0.newFrames >= 5 } })
        }

        // 7. Guards the playhead kept in `take` and handed back by `takeKeptMs` with a real
        // player: a decoder-busy replacement takes the holder's player, and the holder resumes where
        // it was when it is shown again.
        @Test("a holder taken by a decoder-busy replacement resumes at its kept playhead")
        func replacementTakeAndResume() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 1)
            defer { pool.release() }
            let url = rig.movieURL()
            let holder = pool.borrow(key: "rail", url: url, priority: .onScreen)
            holder.play()
            #expect(await waitForPlayback { holder.positionMs > 2_000 })
            var evicted = false
            let observer = pool.observeEviction(of: "rail") { evicted = true }
            defer { pool.removeEvictionObserver(observer, for: "rail") }
            let kept = holder.positionMs

            let story = pool.borrow(key: "story", url: rig.movieURL(), priority: .viewerPage)
            _ = try #require(pool.replaceForDecoderBusy(key: "story", priority: .viewerPage))
            #expect(evicted)
            pool.giveBack(key: "story", player: story, priority: .viewerPage)

            let back = pool.borrow(key: "rail", url: url, priority: .onScreen)
            let resumeMs = try #require(pool.takeKeptMs(for: "rail", player: back))
            #expect(abs(resumeMs - kept) <= 300)
            back.seek(toMillis: resumeMs)
            let log = EventLog(back)
            back.play()
            #expect(await waitForPlayback { !log.firstFrames.isEmpty })
            #expect(abs(back.positionMs - kept) <= 1_000)
        }

        // 8. Guards `onMemoryPressure` with real players: idle ones are destroyed, a held one keeps
        // delivering frames.
        @Test("memory pressure releases free players; a held one keeps delivering frames")
        func memoryPressure() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2)
            defer { pool.release() }
            let held = pool.borrow(key: "held", url: rig.movieURL(), priority: .onScreen)
            let idle = pool.borrow(key: "idle", url: rig.movieURL(), priority: .onScreen)
            pool.giveBack(key: "idle", player: idle, priority: .onScreen)
            let log = EventLog(held)
            held.play()
            #expect(await waitForPlayback { log.newFrames >= 3 })

            pool.onMemoryPressure()

            #expect(idle.avPlayer.currentItem == nil, "the free player is destroyed")
            #expect(pool.livePlayerCount == 1)
            let frames = log.newFrames
            #expect(await waitForPlayback { log.newFrames > frames + 5 })
        }

        // 9. Guards the park in `giveBack` and `trimParked` with real players: an extra given back is
        // reused within 8 s with no new player built, and destroyed after.
        @Test("a parked player is reused within 8 s and destroyed after")
        func parking() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            var built = 0
            let pool = rig.pool(maxPlayers: 1, makePlayer: { item in
                built += 1
                let player = DigiaVideoPlayer(player: AVPlayer(playerItem: item))
                player.output = .pixelBuffers
                return player
            })
            defer { pool.release() }
            let kept = pool.borrow(key: "a", url: rig.movieURL(), priority: .onScreen)
            let extra = pool.borrow(key: "b", url: rig.movieURL(), priority: .onScreen)
            pool.giveBack(key: "b", player: extra, priority: .onScreen)

            let reused = pool.borrow(key: "c", url: rig.movieURL(), priority: .onScreen)
            #expect(reused === extra)
            #expect(built == 2)
            let log = EventLog(reused)
            reused.play()
            #expect(await waitForPlayback { !log.firstFrames.isEmpty })

            pool.giveBack(key: "c", player: reused, priority: .onScreen)
            #expect(await waitForPlayback(timeout: VideoPlayerPool.parkSeconds + 5) { pool.livePlayerCount == 1 })
            #expect(reused.avPlayer.currentItem == nil, "destroyed after 8 s parked")
            _ = kept
        }

        // 10. Guards the range-cache item from the pool's `makeItem`: bytes warmed once play with the
        // origin gone.
        @Test("warmed bytes play with the origin stopped")
        func rangeCacheServesWithoutOrigin() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let url = rig.movieURL()
            _ = await warmVideoBytes(url.absoluteString, bytes: 400 * 1_024, store: rig.store)
            rig.origin.stop()

            let player = player(.pixelBuffers)
            defer { player.release() }
            let log = EventLog(player)
            player.replace(item: rig.item(url))
            player.play()

            #expect(await waitForPlayback { !log.firstFrames.isEmpty && player.positionMs > 1_000 })
            #expect(log.failures.isEmpty)
        }

        // DEV-13 (second player): once the first view has fetched the bytes, another player plays the
        // same URL with no new origin request. Not DEV-14: no concurrent warm here.
        @Test("a second player plays a cached video with zero new origin requests")
        func aSecondPlayerReadsTheCache() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let url = rig.movieURL()
            let first = player(.pixelBuffers)
            defer { first.release() }
            let firstLog = EventLog(first)
            first.replace(item: rig.item(url))
            first.play()
            #expect(await waitForPlayback { !firstLog.firstFrames.isEmpty && first.positionMs > 1_000 })
            first.pause()
            let afterFirst = rig.requests.count
            #expect(afterFirst > 0, "the first player fetched from the origin")

            let second = player(.pixelBuffers)
            defer { second.release() }
            let secondLog = EventLog(second)
            second.replace(item: rig.item(url))
            second.play()
            #expect(await waitForPlayback { !secondLog.firstFrames.isEmpty && second.positionMs > 1_000 })
            #expect(secondLog.failures.isEmpty)
            #expect(rig.requests.count == afterFirst, "the second player read the cache")
        }

        // DEV-25 (new): a video the store evicted is fetched from the origin again.
        @Test("an evicted video is fetched again")
        func anEvictedVideoIsFetchedAgain() async throws {
            let rig = try await DeviceRig.make(maxBytes: 400 * 1_024)
            defer { rig.end() }
            let first = rig.movieURL("first.mp4")
            let second = rig.movieURL("second.mp4")
            await rig.warm(first, bytes: 400 * 1_024)
            await rig.warm(second, bytes: 400 * 1_024)
            let before = rig.requests.count

            let player = player(.pixelBuffers)
            defer { player.release() }
            let log = EventLog(player)
            player.replace(item: rig.item(first))
            player.play()
            #expect(await waitForPlayback { !log.firstFrames.isEmpty && player.positionMs > 1_000 })
            #expect(rig.requests.count > before, "the evicted first video came from the origin again")
        }

        // 11. Guards `videoFailure(of:error:)` through a real player and the real cache: the range
        // cache's 404 and 503 keep their status (the core maps only 400..499, R1-09), and bytes that
        // do not parse are a decode failure.
        @Test("a 404 and a 503 keep their status, a corrupt file is a decode failure")
        func failures() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            for (url, expected) in [(rig.statusURL(404), VideoFailure.http(404)), (rig.statusURL(503), .http(503)),
                                    (rig.corruptURL(), .decode)] {
                let player = player(.pixelBuffers)
                let log = EventLog(player)
                player.replace(item: rig.item(url))
                player.play()
                #expect(await waitForPlayback { !log.failures.isEmpty }, "\(expected)")
                #expect(log.failures.first == expected)
                player.release()
            }
        }

        // FM-12. Guards the generic-type fallback in `mediaCacheUTI(forMimeType:url:)`: an MP4 served
        // as `application/octet-stream` from a URL without a video extension (a signed CDN URL)
        // plays. As `public.data` AVFoundation refused to open it.
        @Test("an MP4 served as octet-stream from a .bin URL plays")
        func octetStreamWithoutExtensionPlays() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.pixelBuffers)
            defer { player.release() }
            let log = EventLog(player)

            player.replace(item: rig.item(rig.movieURL("clip.bin", contentType: "application/octet-stream")))
            player.play()

            #expect(await waitForPlayback { !log.firstFrames.isEmpty || !log.failures.isEmpty })
            #expect(log.failures.isEmpty)
            #expect(log.firstFrames == [.firstFrame(width: 320, height: 240, rotation: 0)])
        }

        // FM-10. Guards `failIfUndecodable` in `DigiaVideoPlayer`: a video track no decoder reads (H.264
        // High 4:4:4 on a device) is ready and its clock runs, yet no frame ever comes and AVFoundation
        // reports nothing. `AVAssetTrack.isDecodable` says so, so the item fails as decode as soon as
        // it is ready, not after seconds of playing. The simulator decodes High 4:4:4, so the answer is
        // the test's: what is under test is the decision on the item's real tracks, and the failure.
        @Test("a video whose tracks are not decodable fails as decode up front")
        func undecodableTrackFailsUpFront() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2, makePlayer: undecodablePlayer)
            defer { pool.release() }
            let video = VideoShowing(pool: pool, spinnerDelay: 10)
            var failures: [VideoShowingFailure] = []

            video.show(VideoShowingSpec(url: rig.movieURL().absoluteString, key: "a"))
            let player = try #require(video.player)
            video.onFailure = { failures.append($0) }

            #expect(await waitForPlayback { !failures.isEmpty })
            #expect(failures == [.player(.decode)])
            #expect(player.positionMs < 1_000, "up front: it had played next to nothing, not seconds")
            #expect(video.player == nil, "a failed showing gives its player back")
            video.close()
        }

        // FM-11. Guards `tracksKnown` in `VideoShowing` and the empty-tracks guard of `failIfUndecodable`: an
        // item with no video track never draws a frame, so a bare showing spun forever while its sound
        // played. It keeps its still, with no spinner, and does not fail, though every video track it
        // could have would be taken for undecodable.
        @Test("an audio-only file shows no spinner and does not fail")
        func audioOnlyShowsNoSpinner() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2, makePlayer: undecodablePlayer)
            defer { pool.release() }
            let video = VideoShowing(pool: pool, spinnerDelay: 0.05)

            video.show(VideoShowingSpec(url: try rig.resourceURL("audio-only.mp4").absoluteString, key: "a"))

            let player = try #require(video.player)
            #expect(await waitForPlayback { player.positionMs > 2_000 })
            #expect(!video.showSpinner)
            #expect(video.failure == nil)
            #expect(video.state == .playing(player))
            video.close()
        }

        // CA-13. Guards `playDirectIfSizeUnknown` and the no-size guard in `runFetch`: an origin
        // that streams with no Content-Length and ignores Range is not cached; the same player
        // opens the origin directly, and the next item for that URL skips the cache. AVPlayer
        // itself refuses such a file ("byte range and no content length", -11850), a network
        // fault, so the showing holds and tries again (rule 11) instead of failing. Through the
        // cache it failed as `decode`, with only the cache's request.
        @Test("a video with no size skips the cache: the same player opens the origin, and a refusal is a network wait")
        func noSizeSkipsTheCache() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2)
            defer { pool.release() }
            let video = VideoShowing(pool: pool, spinnerDelay: 10)
            let url = rig.unsizedMovieURL()
            var failures: [VideoShowingFailure] = []
            video.onFailure = { failures.append($0) }

            video.show(VideoShowingSpec(url: url.absoluteString, key: "a", muted: true))
            let player = try #require(video.player)
            let log = EventLog(player)

            #expect(await waitForPlayback { !log.failures.isEmpty })
            #expect((player.avPlayer.currentItem?.asset as? AVURLAsset)?.url == url, "the same player opened the origin")
            #expect(log.failures.first == .network, "AVPlayer's own refusal, not the cache's decode")
            #expect(failures.isEmpty && video.failure == nil, "a network fault is no failure")
            #expect(rig.requests.filter { $0.path == url.path }.count >= 2, "the cache's probe, then AVPlayer's own request")
            #expect(MediaResourceLoader.isSizeUnknown(url))
            #expect((rig.item(url).asset as? AVURLAsset)?.url == url, "the next item skips the cache")
            video.close()
        }

        // CA-02, PF-05. Guards the partial finish in `LoadingRequestWorker` and the pool handler of
        // `armNetworkRetry` in `VideoShowing`: with the origin unreachable, a video whose head is
        // cached plays that head, then waits where the cache ends, with the spinner and no failure
        // (the view drew no first frame here: before it a network fault holds too), and plays on from
        // there when the network comes back. The timer is set far off, so only the return can.
        @Test("offline before its first frame, a cached head plays, the video waits where it ends, and the network's return resumes")
        func offlineCachedHeadPlaysThenResumes() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2)
            defer { pool.release() }
            let url = rig.movieURL()
            #expect(await rig.warm(url, bytes: 160_000) == 160_000)
            rig.drop(url)
            let video = VideoShowing(pool: pool, spinnerDelay: 60, stallSpinnerDelay: 0.3, networkRetryDelay: 600)
            var failures: [VideoShowingFailure] = []
            video.onFailure = { failures.append($0) }

            video.show(VideoShowingSpec(url: url.absoluteString, key: "a", muted: true))
            let player = try #require(video.player)
            let log = EventLog(player)

            #expect(await waitForPlayback(timeout: 20) { player.positionMs > 2_000 || !log.failures.isEmpty })
            #expect(player.positionMs > 2_000, "the cached head played")
            #expect(await waitForPlayback(timeout: 20) { log.failures == [.network] }, "the player reported the network fault")
            #expect(failures.isEmpty && video.failure == nil, "and the showing shows no failure")
            #expect(video.player === player)
            #expect(await waitForPlayback(timeout: 3) { video.showSpinner }, "it waits with the spinner, after the stall delay")

            rig.restore(url)
            pool.networkReturned()

            #expect(await waitForPlayback(timeout: 20) { player.positionMs > 7_000 }, "plays on past the head")
            #expect(video.failure == nil && failures.isEmpty)
            video.close()
        }

        // Guards `hasFailed` counting an item the player told failed for an unreachable origin
        // (`offlineFailed`), and the timer of `armNetworkRetry`: with only the header of the file cached (the
        // moov box and the first bytes of the media, 9 KB) the item is ready, and a try that fails again
        // while the origin is still down leaves it waiting for good: AVPlayer never asks the cache for its
        // bytes again. So the origin stays down through the first timed try, and the try after it, with the
        // origin back (the path never changes here), must play on a new item.
        @Test("offline with only the header cached, a video waits with the spinner, and the timed try plays it when the origin returns")
        func offlineHeaderOnlyWaitsThenPlays() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2)
            defer { pool.release() }
            let url = rig.movieURL()
            #expect(await rig.warm(url, bytes: 9_000) == 9_000)
            rig.drop(url)
            let video = VideoShowing(pool: pool, spinnerDelay: 10, stallSpinnerDelay: 0.3, networkRetryDelay: 1)
            var failures: [VideoShowingFailure] = []
            video.onFailure = { failures.append($0) }

            video.show(VideoShowingSpec(url: url.absoluteString, key: "a", muted: true))
            let player = try #require(video.player)
            let log = EventLog(player)

            #expect(await waitForPlayback(timeout: 20) { log.failures.contains(.network) }, "the player reported the network fault")
            #expect(failures.isEmpty && video.failure == nil, "and the showing shows no failure")
            #expect(await waitForPlayback { video.showSpinner }, "it waits with the spinner")
            // The first timed try is 1 s after the failure and finds the origin still down; the next is 2 s later.
            try await Task.sleep(nanoseconds: 2_000_000_000)
            #expect(video.failure == nil && failures.isEmpty, "a try that fails again is no failure")

            rig.restore(url)
            #expect(await waitForPlayback(timeout: 30) { player.positionMs > 2_000 }, "the timed try plays")
            #expect(video.failure == nil && failures.isEmpty)
            video.close()
        }

        // Guards the pool handler of `armNetworkRetry` and the spinner over the last frame: the same offline
        // head as above, but the view drew the first frame. The video keeps its player and shows the
        // spinner, and the network's return resumes it where it stopped. The timer is set far off, so only
        // the return can.
        @Test("offline after its first frame, a video holds with the spinner, and the network's return resumes it")
        func offlineAfterFirstFrameHoldsThenResumes() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2)
            defer { pool.release() }
            let url = rig.movieURL()
            #expect(await rig.warm(url, bytes: 160_000) == 160_000)
            rig.drop(url)
            let video = VideoShowing(pool: pool, spinnerDelay: 10, stallSpinnerDelay: 0.3, networkRetryDelay: 600)
            var failures: [VideoShowingFailure] = []
            video.onFailure = { failures.append($0) }

            video.show(VideoShowingSpec(url: url.absoluteString, key: "a", muted: true, hasStill: true))
            let player = try #require(video.player)
            let log = EventLog(player)
            #expect(await waitForPlayback(timeout: 20) { player.positionMs > 500 })
            video.frameShown()

            #expect(await waitForPlayback(timeout: 20) { log.failures == [.network] }, "the player reported the network fault")
            #expect(failures.isEmpty && video.failure == nil, "and the showing shows no failure")
            #expect(video.player === player)
            #expect(await waitForPlayback { video.showSpinner })
            let stoppedAt = player.positionMs
            #expect(stoppedAt > 1_000, "the cached head played")

            rig.restore(url)
            pool.networkReturned()

            // The try plays a new item, which reads 0 until its seek lands: it must never pass through the part
            // before the stop, as a replay from the start would.
            var replayed = false
            #expect(await waitForPlayback(timeout: 20) {
                if (1_000 ..< stoppedAt - 500).contains(player.positionMs) { replayed = true }
                return player.positionMs > 7_000
            }, "plays on past the head")
            #expect(!replayed, "from where it stopped, not from the start")
            #expect(await waitForPlayback { !video.showSpinner })
            #expect(failures.isEmpty && video.failure == nil)
            video.close()
        }

        // CA-14. Guards `rangesServed`, `runsToEnd` and the no-range join in `fetchRemote`: an origin
        // that ignores Range but sends its length plays a file whose index (moov) is at its end, so
        // AVPlayer asks for bytes far ahead of the running download. Those wait for the one download
        // instead of starting the file again from byte 0.
        @Test("an origin without Range plays a moov-at-end file, downloaded once")
        func noRangeOriginDownloadsOnce() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 2)
            defer { pool.release() }
            let url = try rig.noRangeResourceURL("moov-end.mp4")
            let video = VideoShowing(pool: pool, spinnerDelay: 10)

            video.show(VideoShowingSpec(url: url.absoluteString, key: "a", muted: true))
            let player = try #require(video.player)

            #expect(await waitForPlayback(timeout: 20) { player.positionMs > 1_000 || video.failure != nil })
            #expect(video.failure == nil)
            #expect(rig.requests.filter { $0.path == url.path }.count <= 2, "the probe and one whole download")
            video.close()
        }

        // DEV-18
        // Guards the fall-through to `.network` in `videoFailure(error:errorLogStatus:)`: an origin that closes
        // the connection with no response is a network fault, not an author error (`http`, `decode`).
        @Test("a dropped connection is a network failure")
        func aDroppedConnectionIsANetworkFailure() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.pixelBuffers)
            defer { player.release() }
            let log = EventLog(player)

            player.replace(item: rig.item(rig.dropURL()))
            player.play()

            #expect(await waitForPlayback { !log.failures.isEmpty })
            #expect(log.failures.first == .network)
        }

        // 12. Guards the stream path: an HLS stream (which bypasses the cache) plays, and its
        // playlist's 404 is reported as one.
        @Test("an HLS stream plays; its playlist 404 is reported")
        func hls() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let player = player(.pixelBuffers)
            defer { player.release() }
            let log = EventLog(player)
            player.replace(item: rig.item(try rig.hlsURL()))
            player.play()
            #expect(await waitForPlayback { !log.firstFrames.isEmpty && player.positionMs > 1_000 })
            #expect(log.firstFrames == [.firstFrame(width: 160, height: 120, rotation: 0)])

            let missing = rig.statusURL(404, name: "index.m3u8")
            player.replace(item: rig.item(missing))
            player.play()
            #expect(await waitForPlayback { !log.failures.isEmpty })
            #expect(log.failures == [.http(404)])
        }

        // 13. Guards `prepareNeighbour` and the warm in `StoryPlanDriver` with real players: the next
        // page waits muted with its first frame ready before the swipe, and the page after has its
        // bytes fetched.
        @Test("the story plan prepares the next page muted with its first frame, and warms the bytes")
        func storyPlan() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 3)
            defer { pool.release() }
            let stories = (0..<4).map { rig.movieURL("story\($0).mp4") }
            let store = rig.store
            let driver = StoryPlanDriver(pool: pool, warm: { url, _, bytes in
                await warmVideoBytes(url, bytes: bytes, store: store)
            })
            defer { driver.cancelAll() }

            driver.update(
                actions: StoryDownloadPlan.plan(
                    stories: stories.map { _ in .init(isVideo: true) }, currentIndex: 0, firstFrameShown: true,
                    slowNetwork: false),
                urlOf: { stories[$0].absoluteString }, isVideoOf: { _ in true }, keyOf: { "story-\($0)" })

            let next = try #require(driver.heldPlayer(for: 1))
            let log = EventLog(next)
            #expect(next.avPlayer.isMuted)
            #expect(!next.isPlaying)
            // The next page's item is ready, so a hosted view draws its frame at the swipe.
            #expect(await waitForPlayback { next.avPlayer.currentItem?.status == .readyToPlay })
            #expect(await waitForPlayback { !log.firstFrames.isEmpty || next.latestBuffer() != nil })
            #expect(await waitForPlayback {
                rig.origin.requests(for: stories[2].path.dropFirst().description) > 0
            }, "the page after next is warmed")
        }
    }
}

/// What was true when each first frame arrived.
@MainActor
private final class FirstFrameState: DigiaVideoPlayerObserver {
    struct Snapshot: Equatable {
        let itemReady: Bool
        let layerReady: Bool
    }

    private(set) var atFirstFrame: [Snapshot] = []
    private let layer: AVPlayerLayer

    init(_ player: DigiaVideoPlayer, layer: AVPlayerLayer) {
        self.layer = layer
        player.add(observer: self)
    }

    func videoPlayer(_ player: DigiaVideoPlayer, firstFrameWidth width: Double, height: Double, rotation: Int, durationMs: Int64?) {
        atFirstFrame.append(.init(itemReady: player.avPlayer.currentItem?.status == .readyToPlay, layerReady: layer.isReadyForDisplay))
    }
}
