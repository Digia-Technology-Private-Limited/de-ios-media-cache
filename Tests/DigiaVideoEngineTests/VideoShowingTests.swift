import AVFoundation
import Foundation
import Testing

@testable import DigiaVideoEngine

// One test per rule of `VideoShowing` (shared-video-showing-plan.md, Context 1 to 10), on a real
// `VideoPlayerPool` with bare players. Remote URLs are never loaded far enough to matter; the
// retry "after the frame" is driven by hand through a recorded `post`.

extension EngineTests {
    @MainActor
    @Suite("Video showing", .tags(.media, .unit))
    struct VideoShowingTests {
        private func url(_ index: Int) -> String { "https://showing.test/\(index).mp4" }
        /// The Test Kit's movie from disk, for the tests that need a player that becomes ready.
        private let movie = EngineTestkit.workspaceURL()?
            .appendingPathComponent("testkit/mock-server/assets/movie.mp4").absoluteString ?? ""

        private func pool(size: Int, ceiling: Int? = nil) -> VideoPlayerPool {
            VideoPlayerPool(maxPlayers: size, ceiling: ceiling ?? size, makeItem: { AVPlayerItem(url: $0) })
        }

        /// A showing whose "after the frame" retry is held until the test runs it.
        private func showing(_ pool: VideoPlayerPool, spinnerDelay: TimeInterval = 10) -> VideoShowing {
            VideoShowing(pool: pool, spinnerDelay: spinnerDelay, post: { _ in })
        }

        // Guards the `mediaUsableURL` guard in `open`.
        @Test("rule 1: an unusable URL fails at once with invalid_url and borrows nothing")
        func invalidURLFailsWithoutBorrow() {
            let pool = pool(size: 2)
            let video = showing(pool)
            var failures: [VideoShowingFailure] = []
            video.onFailure = { failures.append($0) }

            video.show(VideoShowingSpec(url: "{{video}}", key: "k"))

            #expect(failures == [.invalidURL])
            #expect(video.failure == .invalidURL)
            #expect(pool.heldKeys.isEmpty)
        }

        // Guards `guard retried else { retryPending = true ... }` and `waitOrGiveUp`.
        @Test("rule 2: a refusal retries once after the frame, then waits; a non-waiting one gives up")
        func refusalRetriesThenWaitsOrGivesUp() throws {
            let pool = pool(size: 1)
            let holder = try #require(pool.borrow(key: "a", url: URL(string: url(0))!, priority: .onScreen))

            let waiting = showing(pool)
            waiting.show(VideoShowingSpec(url: url(1), key: "b"))
            #expect(!waiting.isWaiting, "the first refusal does not wait yet")
            // The frame is applied and the holder left in the same turn: the retry gets its player.
            pool.giveBack(key: "a", player: holder, priority: .onScreen)
            waiting.frameApplied()
            #expect(waiting.player === holder)

            var gaveUp = 0
            let rail = showing(pool)
            rail.onGiveUp = { gaveUp += 1 }
            rail.show(VideoShowingSpec(url: url(2), key: "c", waitsForPlayer: false))
            rail.frameApplied()
            #expect(gaveUp == 1)
            #expect(pool.queuedKeys.isEmpty)

            let queued = showing(pool)
            queued.show(VideoShowingSpec(url: url(3), key: "d"))
            queued.frameApplied()
            #expect(queued.isWaiting)
            #expect(pool.queuedKeys == ["d"])
            queued.close()
            waiting.close()
        }

        // Guards `pool.updateWait(waitToken, wantsPlay: playing)` in `setPlaying`.
        @Test("rule 3: wanting to play moves a waiting showing ahead of paused waiters")
        func wantsPlayOrdersTheQueue() throws {
            let pool = pool(size: 1)
            _ = try #require(pool.borrow(key: "a", url: URL(string: url(0))!, priority: .onScreen))
            let first = showing(pool)
            first.show(VideoShowingSpec(url: url(1), key: "b", autoplay: false))
            first.frameApplied()
            let second = showing(pool)
            second.show(VideoShowingSpec(url: url(2), key: "c", autoplay: false))
            second.frameApplied()
            #expect(pool.queuedKeys == ["b", "c"])

            second.setPlaying(true)

            #expect(pool.queuedKeys == ["c", "b"])
            first.close()
            second.close()
        }

        // Guards `evicted()` (still again, then `waitOrGiveUp`) and the wake's borrow.
        @Test("rules 4 and 10: an eviction shows the still and waits; a freed slot wakes it with a player", .enabled(if: testkitAvailable, testkitSkipReason))
        func evictionWaitsThenWakes() async throws {
            let pool = pool(size: 1)
            let video = showing(pool)
            video.show(VideoShowingSpec(url: movie, key: "a"))
            let first = try #require(video.player)
            #expect(await waitUntilEngine { first.avPlayer.currentTime().seconds >= 2 })

            // Stage 1 takes the only player (the pool's eviction observer tells the showing).
            let page = try #require(pool.borrow(key: "story", url: URL(string: movie)!, priority: .viewerPage))
            #expect(video.player == nil)
            #expect(!video.firstFrameShown)
            #expect(video.isWaiting)

            pool.giveBack(key: "story", player: page, priority: .viewerPage)
            #expect(await waitUntilEngine { video.player != nil })
            #expect(!video.isWaiting)
            let woken = try #require(video.player)
            #expect(await waitUntilEngine { woken.avPlayer.rate != 0 })
            #expect(woken.avPlayer.currentTime().seconds >= 1.9, "it resumed at the kept playhead")
            video.close()
        }

        // Guards `spec.startMs ?? pool.takeResumeMs(...)` and the `seekPending` hold in `setPlaying`.
        @Test("rule 5: startMs wins, and the player starts only once that seek lands", .enabled(if: testkitAvailable, testkitSkipReason))
        func startMsWinsAndHoldsPlay() async throws {
            let pool = pool(size: 1)
            let video = showing(pool)
            video.show(VideoShowingSpec(url: movie, key: "a", autoplay: true, startMs: 1_500))

            let player = try #require(video.player)
            #expect(await waitUntilEngine { player.avPlayer.rate != 0 })
            #expect(player.avPlayer.currentTime().seconds >= 1.4, "it started at startMs, not at 0")
            video.close()
        }

        // Guards `releasePlayer()` in `fail` and the `failure == nil` once-guard.
        @Test("rule 6: a failure gives the player back at once, so a waiter starts, and reports once", .enabled(if: testkitAvailable, testkitSkipReason))
        func failureGivesBackAndReportsOnce() async throws {
            let pool = pool(size: 1)
            let failing = showing(pool)
            var failures: [VideoShowingFailure] = []
            failing.onFailure = { failures.append($0) }
            failing.show(VideoShowingSpec(url: movie, key: "a"))
            let player = try #require(failing.player)
            let waiter = showing(pool)
            waiter.show(VideoShowingSpec(url: movie, key: "b"))
            waiter.frameApplied()
            #expect(waiter.isWaiting)

            failing.videoPlayer(player, didFail: .http(404), error: nil)
            failing.videoPlayer(player, didFail: .http(404), error: nil)

            #expect(failures == [.player(.http(404))])
            #expect(failing.player == nil)
            #expect(await waitUntilEngine { waiter.player != nil })
            waiter.close()
            failing.close()
        }

        // Guards `pool.cancelWait` and `pool.giveBack` in `releasePlayer`, and `discard` for an own key.
        @Test("rule 7: close leaves the queue and gives back the hold; a keyless player is destroyed")
        func closeCancelsWaitAndGivesBack() throws {
            let pool = pool(size: 1)
            let holder = showing(pool)
            holder.show(VideoShowingSpec(url: url(0), key: "a"))
            let waiter = showing(pool)
            waiter.show(VideoShowingSpec(url: url(1), key: "b"))
            waiter.frameApplied()
            #expect(pool.queuedKeys == ["b"])

            waiter.close()
            holder.close()

            #expect(pool.queuedKeys.isEmpty)
            #expect(pool.heldKeys.isEmpty)
            #expect(pool.livePlayerCount == 1, "a keyed player is kept for a remount")

            let own = showing(pool)
            own.show(VideoShowingSpec(url: url(2)))
            own.close()
            #expect(pool.heldKeys.isEmpty)
            #expect(pool.livePlayerCount == 0, "a player of the showing's own key is destroyed")
        }

        // Guards `resumeWhenActive = ... rate > 0` in `setAppActive`.
        @Test("rule 8: the background pauses what played; the foreground resumes only that", .enabled(if: testkitAvailable, testkitSkipReason))
        func backgroundResumesOnlyWhatItPaused() async throws {
            let pool = pool(size: 2)
            let playing = showing(pool)
            playing.show(VideoShowingSpec(url: movie, key: "a", autoplay: true))
            let paused = showing(pool)
            paused.show(VideoShowingSpec(url: movie, key: "b", autoplay: false))
            let playingPlayer = try #require(playing.player)
            let pausedPlayer = try #require(paused.player)
            #expect(await waitUntilEngine { playingPlayer.avPlayer.rate != 0 })

            playing.setAppActive(false)
            paused.setAppActive(false)
            #expect(playingPlayer.avPlayer.rate == 0)
            playing.setAppActive(true)
            paused.setAppActive(true)

            #expect(await waitUntilEngine { playingPlayer.avPlayer.rate != 0 })
            #expect(pausedPlayer.avPlayer.rate == 0)
            playing.close()
            paused.close()
        }

        // Guards `if !spec.hasStill` and the first-frame cancel.
        @Test("rule 9: the spinner shows after the delay only with no still and no first frame", .enabled(if: testkitAvailable, testkitSkipReason))
        func spinnerOnlyWithoutStill() async throws {
            let pool = pool(size: 2)
            let bare = showing(pool, spinnerDelay: 0.05)
            bare.show(VideoShowingSpec(url: movie, key: "a", hasStill: false))
            let withStill = showing(pool, spinnerDelay: 0.05)
            withStill.show(VideoShowingSpec(url: movie, key: "b", hasStill: true))

            #expect(!bare.showSpinner)
            #expect(await waitUntilEngine(timeout: 2) { bare.showSpinner })
            #expect(!withStill.showSpinner)

            bare.frameShown()
            #expect(!bare.showSpinner)
            #expect(bare.firstFrameShown)
            bare.close()
            withStill.close()
        }

        // Guards the pool's eviction observer path: a re-point by another holder ends this hold.
        @Test("rule 10: another holder re-pointing the key shows the still, with no polling")
        func repointByAnotherHolderEvicts() throws {
            let pool = pool(size: 2)
            let video = showing(pool)
            var gaveUp = 0
            video.onGiveUp = { gaveUp += 1 }
            video.show(VideoShowingSpec(url: url(0), key: "shared", waitsForPlayer: false))
            #expect(video.player != nil)

            _ = pool.borrow(key: "shared", url: URL(string: url(1))!, priority: .onScreen)

            #expect(video.player == nil)
            #expect(gaveUp == 1)
        }

        // Guards that `fail` reports `onFailure` only (R1-03): give-up is refusal or eviction alone.
        @Test("rule 6: a failure of a showing that does not wait reports onFailure and never gives up")
        func failureDoesNotGiveUp() throws {
            let pool = pool(size: 1)
            let video = showing(pool)
            var gaveUp = 0
            var failures: [VideoShowingFailure] = []
            video.onGiveUp = { gaveUp += 1 }
            video.onFailure = { failures.append($0) }
            video.show(VideoShowingSpec(url: url(0), key: "a", waitsForPlayer: false))
            let player = try #require(video.player)

            video.videoPlayer(player, didFail: .http(404), error: nil)

            #expect(failures == [.player(.http(404))])
            #expect(gaveUp == 0)
            #expect(video.state == .failed(.player(.http(404))))
        }

        // Guards `refreshState()`: the published state follows the showing (R1-04).
        @Test("state: pending, waiting, paused or playing from the rate, failed", .enabled(if: testkitAvailable, testkitSkipReason))
        func stateFollowsTheShowing() async throws {
            let pool = pool(size: 1)
            let holder = showing(pool)
            holder.show(VideoShowingSpec(url: movie, key: "a", autoplay: false))
            let held = try #require(holder.player)
            #expect(holder.state == .paused(held))
            holder.setPlaying(true)
            #expect(await waitUntilEngine { holder.state == .playing(held) })

            let waiter = showing(pool)
            waiter.show(VideoShowingSpec(url: url(1), key: "b"))
            #expect(waiter.state == .pending, "refused once, the retry is pending")
            waiter.frameApplied()
            #expect(waiter.state == .waiting)

            let invalid = showing(pool)
            invalid.show(VideoShowingSpec(url: "{{video}}", key: "c"))
            #expect(invalid.state == .failed(.invalidURL))
            waiter.close()
            holder.close()
            #expect(holder.state == .pending)
        }

        // Guards `reset()` keeping `appPaused` when `open` replaces the showing (R1-05).
        @Test("rule 8: a new URL shown while inactive stays paused until the app is active", .enabled(if: testkitAvailable, testkitSkipReason))
        func newURLWhileInactiveStaysPaused() async throws {
            let pool = pool(size: 2)
            let video = showing(pool)
            video.show(VideoShowingSpec(url: url(0), key: "a", autoplay: true))
            video.setAppActive(false)

            video.show(VideoShowingSpec(url: movie, key: "b", autoplay: true))
            let player = try #require(video.player)
            try await Task.sleep(nanoseconds: 500_000_000)
            #expect(player.avPlayer.rate == 0, "it stays paused in the background")

            video.setAppActive(true)
            #expect(await waitUntilEngine { player.avPlayer.rate != 0 })
            video.close()
        }
    }
}
