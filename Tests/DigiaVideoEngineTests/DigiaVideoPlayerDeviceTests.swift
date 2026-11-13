import AVFoundation
import CoreVideo
import Foundation
import Testing
import UIKit

import DigiaMediaCache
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
            let player = try #require(pool.borrow(key: "k", url: a, priority: .onScreen))
            let log = EventLog(player)
            player.seek(toMillis: 6_000)
            player.play()
            #expect(await waitForPlayback { !log.firstFrames.isEmpty && player.positionMs > 6_000 })

            let again = pool.borrow(key: "k", url: b, priority: .onScreen)
            #expect(again === player, "a re-point keeps the wrapper")
            let resetAt = try #require(log.events.lastIndex(of: .reset("b.mp4")))
            again?.play()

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

        // 5. Guards the ceiling check in `borrow` with real players: every holder up to the ceiling
        // delivers frames at once, and the next Stage-2 borrow is refused and reported.
        @Test("up to the ceiling every real player delivers frames; the next borrow is refused")
        func ceilingWithRealPlayers() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            var refused = 0
            let pool = rig.pool(maxPlayers: 2, ceiling: 3, onCeilingRefused: { refused += 1 })
            defer { pool.release() }
            var logs: [EventLog] = []
            for index in 0..<3 {
                let player = try #require(pool.borrow(key: "k\(index)", url: rig.movieURL(), priority: .onScreen))
                logs.append(EventLog(player))
                player.play()
            }

            #expect(pool.borrow(key: "k3", url: rig.movieURL(), priority: .onScreen) == nil)
            #expect(refused == 1)
            #expect(await waitForPlayback { logs.allSatisfy { !$0.firstFrames.isEmpty && $0.newFrames >= 5 } })
        }

        // 6. Guards `wakeWaiters` with real players: a release wakes the first waiter, which then
        // borrows and delivers frames.
        @Test("a release wakes the first waiter, which delivers frames")
        func waitAndWake() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 1, ceiling: 1)
            defer { pool.release() }
            let first = rig.movieURL()
            let holder = try #require(pool.borrow(key: "a", url: first, priority: .onScreen))
            let waiting = rig.movieURL()
            #expect(pool.borrow(key: "b", url: waiting, priority: .onScreen) == nil)
            var woken = false
            _ = pool.wait(key: "b", url: waiting, priority: .onScreen, wantsPlay: true) { woken = true }

            pool.giveBack(key: "a", player: holder, priority: .onScreen)
            #expect(!woken, "never inside the call that freed the slot")
            #expect(await waitForPlayback { woken })

            let player = try #require(pool.borrow(key: "b", url: waiting, priority: .onScreen))
            let log = EventLog(player)
            player.play()
            #expect(await waitForPlayback { !log.firstFrames.isEmpty && log.newFrames >= 3 },
                    "events \(log.events), frames \(log.newFrames)")
        }

        // 7. Guards the playhead kept in `take` and handed back by `takeResumeMs` with a real
        // player: Stage 1 takes the holder's player, and the holder resumes where it was.
        @Test("a holder taken by Stage 1 resumes at its kept playhead")
        func stageOneTakeAndResume() async throws {
            let rig = try await DeviceRig.make()
            defer { rig.end() }
            let pool = rig.pool(maxPlayers: 1, ceiling: 1)
            defer { pool.release() }
            let url = rig.movieURL()
            let holder = try #require(pool.borrow(key: "rail", url: url, priority: .onScreen))
            holder.play()
            #expect(await waitForPlayback { holder.positionMs > 2_000 })
            var evicted = false
            let observer = pool.observeEviction(of: "rail") { evicted = true }
            defer { pool.removeEvictionObserver(observer, for: "rail") }
            var woken = false
            let kept = holder.positionMs

            let story = try #require(pool.borrow(key: "story", url: rig.movieURL(), priority: .viewerPage))
            #expect(evicted)
            _ = pool.wait(key: "rail", url: url, priority: .onScreen, wantsPlay: true) { woken = true }
            pool.giveBack(key: "story", player: story, priority: .viewerPage)
            #expect(await waitForPlayback { woken })

            let back = try #require(pool.borrow(key: "rail", url: url, priority: .onScreen))
            let resumeMs = try #require(pool.takeResumeMs(for: "rail", player: back))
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
            let held = try #require(pool.borrow(key: "held", url: rig.movieURL(), priority: .onScreen))
            let idle = try #require(pool.borrow(key: "idle", url: rig.movieURL(), priority: .onScreen))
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
            let pool = rig.pool(maxPlayers: 1, ceiling: 3, makePlayer: { item in
                built += 1
                let player = DigiaVideoPlayer(player: AVPlayer(playerItem: item))
                player.output = .pixelBuffers
                return player
            })
            defer { pool.release() }
            let kept = try #require(pool.borrow(key: "a", url: rig.movieURL(), priority: .onScreen))
            let extra = try #require(pool.borrow(key: "b", url: rig.movieURL(), priority: .onScreen))
            pool.giveBack(key: "b", player: extra, priority: .onScreen)

            let reused = try #require(pool.borrow(key: "c", url: rig.movieURL(), priority: .onScreen))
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
