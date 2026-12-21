import AVFoundation
import Foundation
import Testing

@testable import DigiaVideoEngine

// One test per rule of `VideoShowing` (shared-video-showing-plan.md, Context 1 to 10), on a real
// `VideoPlayerPool` with bare players. Remote URLs are never loaded far enough to matter; a
// decoder-busy failure is delivered by hand through the player observer call.

extension EngineTests {
    @MainActor
    @Suite("Video showing", .tags(.media, .unit))
    struct VideoShowingTests {
        private func url(_ index: Int) -> String { "https://showing.test/\(index).mp4" }
        /// The Test Kit's movie from disk, for the tests that need a player that becomes ready.
        private let movie = EngineTestkit.workspaceURL()?
            .appendingPathComponent("testkit/mock-server/assets/movie.mp4").absoluteString ?? ""

        private func pool(size: Int) -> VideoPlayerPool {
            VideoPlayerPool(maxPlayers: size, makeItem: { AVPlayerItem(url: $0) })
        }

        private func showing(_ pool: VideoPlayerPool, spinnerDelay: TimeInterval = 10) -> VideoShowing {
            VideoShowing(pool: pool, spinnerDelay: spinnerDelay)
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

        // Guards the `replaceForDecoderBusy` branch in `decoderBusy`: before the item is ready the showing
        // takes the other video's player and plays on a new item, with no failure.
        @Test("rule 2: decoder busy at open takes another video's player and plays on, with no failure")
        func decoderBusyReplaces() async throws {
            let pool = pool(size: 3)
            let other = showing(pool)
            other.show(VideoShowingSpec(url: url(0), key: "a", autoplay: false))
            let video = showing(pool)
            var failures: [VideoShowingFailure] = []
            video.onFailure = { failures.append($0) }
            video.show(VideoShowingSpec(url: url(1), key: "b", loop: true, muted: true, volume: 0.5))
            let player = try #require(video.player)
            let failedItem = player.avPlayer.currentItem

            video.videoPlayer(player, didFail: .decoderBusy, error: nil)

            #expect(other.player == nil)
            #expect(other.state == .waiting)
            #expect(video.player === player)
            #expect(player.avPlayer.currentItem !== failedItem)
            #expect(failures.isEmpty)
            #expect(video.failure == nil)
            // The swap adopts a new item, which resets the player to volume 1, unmuted and not
            // looping: the authored mute, volume and loop are put back, as in `attemptBorrow`.
            #expect(player.avPlayer.isMuted, "muted stays muted after the recovery swap")
            #expect(player.avPlayer.volume == 0.5, "the authored volume survives the recovery swap")
            var ended = 0
            video.onEnded = { ended += 1 }
            NotificationCenter.default.post(
                name: .AVPlayerItemDidPlayToEndTime, object: player.avPlayer.currentItem)
            #expect(
                await waitUntilEngine(timeout: 0.5) { ended > 0 } == false,
                "looping survives the recovery swap: the end restarts instead of ending")
            video.close()
            other.close()
        }

        // Guards `replace: spec.replaceOnDecoderBusy` and the fall-through to `releaseLease()` in
        // `decoderBusy`: the prop off shows the still, gives its hold back and takes nobody's player.
        @Test("rule 2: replaceOnDecoderBusy false shows the still and takes nobody's player")
        func decoderBusyWithReplaceOffShowsStill() throws {
            let pool = pool(size: 3)
            let other = showing(pool)
            other.show(VideoShowingSpec(url: url(0), key: "a", autoplay: false))
            let video = showing(pool)
            var failures: [VideoShowingFailure] = []
            video.onFailure = { failures.append($0) }
            video.show(VideoShowingSpec(url: url(1), key: "b", replaceOnDecoderBusy: false))
            let player = try #require(video.player)

            video.videoPlayer(player, didFail: .decoderBusy, error: nil)

            #expect(video.player == nil)
            #expect(video.state == .waiting)
            #expect(failures.isEmpty)
            #expect(other.player != nil)
            #expect(pool.heldKeys == ["a"])
            video.close()
            other.close()
        }

        // Guards `!replacedThisGrant` in `decoderBusy`: one replacement per grant; a second busy
        // shows the still and takes nobody else's player.
        @Test("rule 2: a second decoder busy in one grant shows the still and takes no second player")
        func secondBusyShowsStill() throws {
            let pool = pool(size: 4)
            var reports: [Bool] = []
            pool.onDecoderBusy = { reports.append($1) }
            let a = showing(pool), c = showing(pool)
            a.show(VideoShowingSpec(url: url(0), key: "a", autoplay: false))
            c.show(VideoShowingSpec(url: url(2), key: "c", autoplay: false))
            let video = showing(pool)
            video.show(VideoShowingSpec(url: url(1), key: "b"))
            let player = try #require(video.player)

            video.videoPlayer(player, didFail: .decoderBusy, error: nil)
            #expect(video.player === player)
            #expect(pool.heldKeys.count == 2, "one victim taken")

            video.videoPlayer(player, didFail: .decoderBusy, error: nil)
            #expect(video.player == nil)
            #expect(video.state == .waiting)
            #expect(pool.heldKeys.count == 1, "the second busy took nobody: b's hold went back, one of a/c remains")
            #expect(reports == [true, false])
            video.close(); a.close(); c.close()
        }

        // Guards the `taken ?? lost ?? spec.startMs` order in `attemptBorrow` for Stage 2: a taken video
        // with an authored start resumes at its kept playhead, a story page restarts at its own start.
        @Test("rule 5: a taken Stage-2 video resumes at its kept playhead over its startMs; a story page restarts", .enabled(if: testkitAvailable, testkitSkipReason))
        func takenKeptPlayheadBeatsStartMs() async throws {
            let pool = pool(size: 2)
            let video = showing(pool)
            let spec = VideoShowingSpec(url: movie, key: "a", startMs: 500)
            video.show(spec)
            let first = try #require(video.player)
            #expect(await waitUntilEngine { first.avPlayer.currentTime().seconds >= 2.5 })

            let taker = showing(pool)
            taker.show(VideoShowingSpec(url: url(1), key: "b"))
            let takerPlayer = try #require(taker.player)
            taker.videoPlayer(takerPlayer, didFail: .decoderBusy, error: nil)
            #expect(video.player == nil)
            taker.close()

            video.setPlaying(true)
            let back = try #require(video.player)
            #expect(await waitUntilEngine { back.avPlayer.rate != 0 })
            #expect(back.avPlayer.currentTime().seconds >= 2.4, "kept playhead, not startMs 500")
            video.close()

            // The same take for a story page: it ignores the kept playhead and starts at its own. The taken page is
            // a neighbour (viewerNext): the visible page is never taken (G-05), a neighbour may be.
            let page = showing(pool)
            let pageSpec = VideoShowingSpec(url: movie, key: "p", priority: .viewerNext, startMs: 500)
            page.show(pageSpec)
            let pagePlayer = try #require(page.player)
            #expect(await waitUntilEngine { pagePlayer.avPlayer.currentTime().seconds >= 2.5 })
            let other = showing(pool)
            other.show(VideoShowingSpec(url: url(3), key: "q", priority: .viewerPage))
            let otherPlayer = try #require(other.player)
            other.videoPlayer(otherPlayer, didFail: .decoderBusy, error: nil)
            #expect(page.player == nil)
            other.close()
            page.setPlaying(true)
            let pageBack = try #require(page.player)
            #expect(await waitUntilEngine { pageBack.avPlayer.rate != 0 })
            #expect(pageBack.avPlayer.currentTime().seconds < 2.0, "a story page restarts at its startMs")
            page.close()
        }

        // Guards `pool.reportDecoderBusy` and `onGiveUp` on the reclaim path in `decoderBusy`.
        @Test("rule 2: a reclaim reports decoder busy with replaced false and fires onGiveUp", .enabled(if: testkitAvailable, testkitSkipReason))
        func reclaimReportsAndGivesUp() async throws {
            let pool = pool(size: 3)
            var reports: [(Int, Bool)] = []
            pool.onDecoderBusy = { reports.append(($0, $1)) }
            let video = showing(pool)
            var gaveUp = 0
            video.onGiveUp = { gaveUp += 1 }
            video.show(VideoShowingSpec(url: movie, key: "b"))
            let player = try #require(video.player)
            #expect(await waitUntilEngine { player.avPlayer.currentTime().seconds >= 1 })

            video.videoPlayer(player, didFail: .decoderBusy, error: nil)

            #expect(video.player == nil)
            #expect(reports.count == 1 && reports[0].1 == false && reports[0].0 == 1)
            #expect(gaveUp == 1)
            video.close()
        }

        // Guards `!itemWasReady` in `decoderBusy`: the OS reclaiming a ready video's decoder takes
        // nobody's player; the still shows, and a tap borrows again at the kept playhead (`lostAtMs`).
        @Test("rule 4: a reclaimed decoder shows the still, replaces nobody, and a tap resumes at the playhead", .enabled(if: testkitAvailable, testkitSkipReason))
        func reclaimShowsStillThenTapResumes() async throws {
            let pool = pool(size: 3)
            // A local file, so the other video's item never fails on its own.
            let other = showing(pool)
            other.show(VideoShowingSpec(url: movie, key: "a", autoplay: false))
            let video = showing(pool)
            video.show(VideoShowingSpec(url: movie, key: "b"))
            let player = try #require(video.player)
            #expect(await waitUntilEngine { player.avPlayer.currentTime().seconds >= 2 })

            video.videoPlayer(player, didFail: .decoderBusy, error: nil)
            #expect(video.player == nil)
            #expect(other.player != nil, "a reclaim takes nobody's player")

            video.setPlaying(true)
            let back = try #require(video.player)
            #expect(await waitUntilEngine { back.avPlayer.rate != 0 })
            #expect(back.avPlayer.currentTime().seconds >= 1.9, "it resumed at its playhead")
            video.close()
            other.close()
        }

        // Guards `evicted()` keeping the request with no retry, and `attemptBorrow()` in `setPlaying`: a
        // video whose player was taken stays on its still, even when the taker leaves or the spec is
        // shown again unchanged; a tap borrows again at the pool's kept playhead.
        @Test("rule 4: a taken video stays on its still, with no automatic retake, until tapped; then it resumes", .enabled(if: testkitAvailable, testkitSkipReason))
        func takenVideoWaitsForTapThenResumes() async throws {
            let pool = pool(size: 2)
            let video = showing(pool)
            let spec = VideoShowingSpec(url: movie, key: "a")
            video.show(spec)
            let first = try #require(video.player)
            #expect(await waitUntilEngine { first.avPlayer.currentTime().seconds >= 2 })

            let taker = showing(pool)
            taker.show(VideoShowingSpec(url: url(1), key: "b"))
            let takerPlayer = try #require(taker.player)
            taker.videoPlayer(takerPlayer, didFail: .decoderBusy, error: nil)
            #expect(video.player == nil)
            #expect(!video.firstFrameShown)

            taker.close()
            video.show(spec)
            try await Task.sleep(nanoseconds: 200_000_000)
            #expect(video.player == nil, "no automatic retake, and a plain update does not borrow")

            video.setPlaying(true)
            let back = try #require(video.player)
            #expect(await waitUntilEngine { back.avPlayer.rate != 0 })
            #expect(back.avPlayer.currentTime().seconds >= 1.9, "it resumed at the kept playhead")
            video.close()
        }

        // Guards `spec.startMs ?? idle` for a plain remount (no take) and the `seekPending` hold in `setPlaying`.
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

        // Guards the `seekPending` hold at the top of `frameShown` and the `frameShown()` call at the end of the
        // start seek's completion: a reel that returns to an evicted player must not drop its still for frame 0.
        @Test("opted in, no first frame is reported before the start seek lands; off, it is reported at once", .enabled(if: testkitAvailable, testkitSkipReason))
        func firstFrameWaitsForTheStartSeek() async throws {
            for optedIn in [true, false] {
                let pool = pool(size: 1)
                let video = showing(pool)
                var playheadAtFirstFrame: [Double] = []
                video.onFirstFrame = { playheadAtFirstFrame.append(video.player?.avPlayer.currentTime().seconds ?? -1) }
                var spec = VideoShowingSpec(url: movie, key: "a", autoplay: false, startMs: 2_000)
                spec.holdsFirstFrameForStartSeek = optedIn
                video.show(spec)

                // The view reports its first frame while the start seek is still pending (the item is not ready).
                video.frameShown()
                if optedIn {
                    #expect(playheadAtFirstFrame.isEmpty, "held while the start seek is pending")
                    #expect(await waitUntilEngine { !playheadAtFirstFrame.isEmpty }, "reported by the seek's completion")
                    #expect(playheadAtFirstFrame.first.map { $0 >= 1.9 } == true, "and only after it landed: \(playheadAtFirstFrame)")
                } else {
                    #expect(playheadAtFirstFrame.count == 1, "off: reported at once, before the seek")
                }
                #expect(video.firstFrameShown)
                video.close()
            }
        }

        // SHOW-15 (the `onGiveUp` assertion below)
        // Guards `releasePlayer()` in `fail` and the `failure == nil` once-guard.
        @Test("rule 6: a failure gives the player back at once and reports once")
        func failureGivesBackAndReportsOnce() throws {
            let pool = pool(size: 1)
            let failing = showing(pool)
            var failures: [VideoShowingFailure] = []
            var gaveUp = 0
            failing.onFailure = { failures.append($0) }
            failing.onGiveUp = { gaveUp += 1 }
            failing.show(VideoShowingSpec(url: url(0), key: "a"))
            let player = try #require(failing.player)

            failing.videoPlayer(player, didFail: .http(404), error: nil)
            failing.videoPlayer(player, didFail: .http(404), error: nil)

            #expect(failures == [.player(.http(404))])
            // SHOW-15: only a showing that fell back to its still with no player gives up, never a failure.
            #expect(gaveUp == 0)
            #expect(failing.player == nil)
            #expect(failing.state == .failed(.player(.http(404))))
            #expect(pool.heldKeys.isEmpty)
            failing.close()
        }

        // Guards `pool.reRank` and the `self.lease = ...` that follows it in `reRankLease`: without the
        // first the pool keeps the old rank; without the second `close` gives back a hold of the old
        // rank, which the pool no longer has, and the new one is never freed.
        @Test("a changed rank moves the hold in place: the same player, no new first frame, and close frees the new hold")
        func aChangedRankMovesTheHoldInPlace() throws {
            let pool = pool(size: 3)
            let video = showing(pool)
            var firstFrames = 0
            var gaveUp = 0
            video.onFirstFrame = { firstFrames += 1 }
            video.onGiveUp = { gaveUp += 1 }
            video.show(VideoShowingSpec(url: url(0), key: "a", priority: .viewerNext, autoplay: false))
            let player = try #require(video.player)
            video.frameShown()

            video.show(VideoShowingSpec(url: url(0), key: "a", priority: .viewerPage, autoplay: false))
            video.frameShown()

            #expect(video.player === player)
            #expect(pool.priority(of: "a") == .viewerPage)
            #expect(firstFrames == 1, "the first frame is not shown again: nothing was reopened")
            #expect(gaveUp == 0)

            video.show(VideoShowingSpec(url: url(0), key: "a", priority: .viewerPrev, autoplay: false))
            #expect(pool.priority(of: "a") == .viewerPrev)
            video.close()
            #expect(pool.heldKeys.isEmpty, "close gave back the hold it has now, not the one it opened with")
        }

        // Guards `fail`'s `pool.recordFailure` and the `usesNegativeCache` branch of `attemptBorrow`: a 404
        // met by a showing that did not opt in is what an opted-in one is refused with, and one that did
        // not opt in still tries the link. A 5xx is never remembered.
        @Test("rule 6: an opted-in showing fails at once for a link that failed with a 4xx; one that did not opt in tries it")
        func optedInShowingFailsAtOnceForAKnownFailure() throws {
            let pool = pool(size: 3)
            let met = showing(pool)
            met.show(VideoShowingSpec(url: url(0), key: "a"))
            met.videoPlayer(try #require(met.player), didFail: .http(404), error: nil)
            let serverError = showing(pool)
            serverError.show(VideoShowingSpec(url: url(1), key: "s"))
            serverError.videoPlayer(try #require(serverError.player), didFail: .http(503), error: nil)

            var failures: [VideoShowingFailure] = []
            let optedIn = showing(pool)
            optedIn.onFailure = { failures.append($0) }
            var spec = VideoShowingSpec(url: url(0), key: "b")
            spec.usesNegativeCache = true
            optedIn.show(spec)

            #expect(failures == [.player(.http(404))])
            #expect(optedIn.player == nil)
            #expect(pool.heldKeys.isEmpty, "nothing was borrowed")

            let plain = showing(pool)
            plain.show(VideoShowingSpec(url: url(0), key: "c"))
            #expect(plain.player != nil, "not opted in: the link is tried again")

            let retried = showing(pool)
            var retriedSpec = VideoShowingSpec(url: url(1), key: "r")
            retriedSpec.usesNegativeCache = true
            retried.show(retriedSpec)
            #expect(retried.player != nil, "a 5xx is not remembered, even for an opted-in showing")

            // P1r1-01/02: the key is the full URL. A 403 on a signed link does not block the re-signed
            // one, and a 429 is not remembered at all.
            let signed = showing(pool)
            signed.show(VideoShowingSpec(url: url(2) + "?sig=one", key: "g"))
            signed.videoPlayer(try #require(signed.player), didFail: .http(403), error: nil)
            let throttled = showing(pool)
            throttled.show(VideoShowingSpec(url: url(3), key: "t"))
            throttled.videoPlayer(try #require(throttled.player), didFail: .http(429), error: nil)
            var resignedSpec = VideoShowingSpec(url: url(2) + "?sig=two", key: "g2")
            resignedSpec.usesNegativeCache = true
            let resigned = showing(pool)
            resigned.show(resignedSpec)
            #expect(resigned.player != nil, "a re-signed link is a new link")
            var sameSpec = VideoShowingSpec(url: url(2) + "?sig=one", key: "g3")
            sameSpec.usesNegativeCache = true
            let same = showing(pool)
            same.show(sameSpec)
            #expect(same.player == nil, "the identical link is refused at once")
            var throttledSpec = VideoShowingSpec(url: url(3), key: "t2")
            throttledSpec.usesNegativeCache = true
            let again = showing(pool)
            again.show(throttledSpec)
            #expect(again.player != nil, "a 429 is not remembered")
            plain.close(); retried.close(); resigned.close(); again.close()
        }

        // Guards `pool.giveBack` in `releaseLease`, and `discard` for an own key.
        @Test("rule 7: close gives back the hold; a keyless player is destroyed")
        func closeGivesBack() {
            let pool = pool(size: 1)
            let holder = showing(pool)
            holder.show(VideoShowingSpec(url: url(0), key: "a"))

            holder.close()

            #expect(pool.heldKeys.isEmpty)
            #expect(pool.livePlayerCount == 1, "a keyed player is kept for a remount")

            let own = showing(pool)
            own.show(VideoShowingSpec(url: url(2)))
            own.close()
            #expect(pool.heldKeys.isEmpty)
            #expect(pool.livePlayerCount == 0, "a player of the showing's own key is destroyed")
        }

        // SHOW-19 (the double-background part at the end)
        // Guards `resumeWhenActive = wantsPlaying ...` in `setAppActive`, and `guard !appPaused` in its first branch.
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

            // SHOW-19: willResign then didEnterBackground. The second signal finds the player the first
            // one paused, and must not turn the resume flag off.
            playing.setAppActive(false)
            playing.setAppActive(false)
            playing.setAppActive(true)
            #expect(await waitUntilEngine { playingPlayer.avPlayer.rate != 0 }, "a second background signal kept the resume flag")
            playing.close()
            paused.close()
        }

        // Guards `resumeWhenActive = wantsPlaying ...` in `setAppActive`: an autoplay video
        // backgrounded before its item is ready (its rate is still 0, so the old rate check read
        // it as "not playing") still resumes in the foreground instead of freezing.
        @Test("rule 8: an autoplay video backgrounded while still loading resumes in the foreground", .enabled(if: testkitAvailable, testkitSkipReason))
        func backgroundWhileLoadingResumes() async throws {
            let pool = pool(size: 1)
            let video = showing(pool)
            video.show(VideoShowingSpec(url: movie, key: "a", autoplay: true))
            let player = try #require(video.player)
            // No await before this point: readiness lands on a later main-queue turn, so the
            // item deterministically is not ready yet even though the video wants to play.
            #expect(video.wantsPlaying)
            #expect(player.avPlayer.rate == 0)

            video.setAppActive(false)
            video.setAppActive(true)

            #expect(await waitUntilEngine { player.avPlayer.rate != 0 }, "it resumes once ready instead of freezing")
            video.close()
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

        // Guards `isStalled` (the first-frame gate), the `stallSpinnerDelay` wait in `refreshStallSpinner`
        // and its lowering. A paused player makes no status changes of its own, so the stall is the test's.
        @Test("rule 11: a wait for data shows the spinner after the delay, only past the first frame, also with a still", .enabled(if: testkitAvailable, testkitSkipReason))
        func stallSpinnerPastFirstFrame() async throws {
            let pool = pool(size: 2)
            let video = VideoShowing(pool: pool, spinnerDelay: 10, stallSpinnerDelay: 0.5)
            video.show(VideoShowingSpec(url: movie, key: "a", autoplay: false, hasStill: true))
            // The real player reports its own status as the item becomes ready, which would end the
            // test's waits: let that pass first.
            let player = try #require(video.player)
            #expect(await waitUntilEngine { player.avPlayer.currentItem?.status == .readyToPlay })
            try await Task.sleep(nanoseconds: 300_000_000)

            // Before the first frame a wait is the still's business: no spinner, however long.
            video.timeControlChanged(stalled: true)
            try await Task.sleep(nanoseconds: 700_000_000)
            #expect(!video.showSpinner)
            video.timeControlChanged(stalled: false)

            video.frameShown()
            video.timeControlChanged(stalled: true)
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(!video.showSpinner, "a short wait shows nothing")
            #expect(await waitUntilEngine(timeout: 3) { video.showSpinner }, "a wait of the delay shows it")
            video.timeControlChanged(stalled: false)
            #expect(!video.showSpinner, "it goes when the video plays again")

            // A wait that ends before the delay never shows it.
            video.timeControlChanged(stalled: true)
            video.timeControlChanged(stalled: false)
            try await Task.sleep(nanoseconds: 700_000_000)
            #expect(!video.showSpinner)
            video.close()
        }

        // Guards the hold in `holdForNetwork`, the `!self.networkStall` guard in `watchRate` (a failed item
        // reads as paused, which must not become the play intent), and the timer in `armNetworkRetry`. The
        // missing file fails as the player reports a network fault, and the pool gives the next try a new item.
        @Test("rule 11: a network failure after the first frame holds the video and tries again", .enabled(if: testkitAvailable, testkitSkipReason))
        func networkFailureAfterFirstFrameHolds() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("showing-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let clip = folder.appendingPathComponent("clip.mp4")
            let pool = pool(size: 3)
            let held = VideoShowing(pool: pool, spinnerDelay: 10, stallSpinnerDelay: 0.1, networkRetryDelay: 0.2)
            var failures: [VideoShowingFailure] = []
            held.onFailure = { failures.append($0) }

            held.show(VideoShowingSpec(url: clip.absoluteString, key: "held", hasStill: true))
            held.frameShown()

            let player = try #require(held.player)
            let first = player.avPlayer.currentItem
            #expect(await waitUntilEngine { player.avPlayer.currentItem !== first }, "it tried again, on a new item")
            #expect(held.failure == nil && failures.isEmpty)
            #expect(held.player === player, "it keeps its player")
            #expect(await waitUntilEngine { held.showSpinner })

            held.userPause()
            #expect(!held.showSpinner, "a paused video waits for nothing")
            held.userPlay()
            #expect(await waitUntilEngine { held.showSpinner })

            try FileManager.default.copyItem(at: URL(string: movie)!, to: clip)
            #expect(await waitUntilEngine(timeout: 10) { player.positionMs > 500 }, "the next try plays")
            #expect(await waitUntilEngine { !held.showSpinner })
            #expect(held.failure == nil && failures.isEmpty)
            held.close()
        }

        // Guards the `.network` branch of `didFail` (no `firstFrameShown` gate), the `networkStall` term of
        // `isStalled` (no first-frame gate), the `hasStill` lowering in `refreshStallSpinner` and the timer in
        // `armNetworkRetry`. The pool's path monitor reports no change on the test machine, so only the timer
        // tries again, as on a bad connection whose path stays satisfied.
        @Test("rule 11: a network failure before the first frame holds the video on its still with the spinner, and plays when the file appears", .enabled(if: testkitAvailable, testkitSkipReason))
        func networkFailureBeforeFirstFrameHolds() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("showing-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let clip = folder.appendingPathComponent("clip.mp4")
            let pool = pool(size: 2)
            let video = VideoShowing(pool: pool, spinnerDelay: 10, stallSpinnerDelay: 0.1, networkRetryDelay: 0.2)
            var failures: [VideoShowingFailure] = []
            video.onFailure = { failures.append($0) }

            video.show(VideoShowingSpec(url: clip.absoluteString, key: "k", hasStill: true))
            let player = try #require(video.player)
            let first = player.avPlayer.currentItem

            #expect(await waitUntilEngine { player.avPlayer.currentItem !== first }, "the timer tried again, on a new item")
            #expect(video.failure == nil && failures.isEmpty, "no failed box, no failure reported")
            #expect(!video.firstFrameShown)
            #expect(video.player === player, "it keeps its player")
            #expect(await waitUntilEngine { video.showSpinner }, "the spinner shows over the still")

            try FileManager.default.copyItem(at: URL(string: movie)!, to: clip)
            #expect(await waitUntilEngine(timeout: 10) { player.positionMs > 500 }, "the next try plays")
            #expect(await waitUntilEngine(timeout: 1) { !video.showSpinner }, "with a still, the spinner goes when it plays")
            #expect(video.failure == nil && failures.isEmpty)
            video.close()
        }

        // Guards the pool's eviction observer path: a re-point by another holder ends this hold.
        @Test("rule 10: another holder re-pointing the key shows the still, with no polling")
        func repointByAnotherHolderEvicts() {
            let pool = pool(size: 2)
            let video = showing(pool)
            video.show(VideoShowingSpec(url: url(0), key: "shared"))
            #expect(video.player != nil)

            _ = pool.borrow(key: "shared", url: URL(string: url(1))!, priority: .onScreen)

            #expect(video.player == nil)
            #expect(video.state == .waiting)
        }

        // Guards the `reused.url != url` re-point in `VideoPlayerPool.borrow` as `show` reaches it (N5): a
        // new URL under the same key (a dark-mode toggle) plays on the one player, with nothing left held.
        @Test("rule 3: a new URL under the same key re-points the one player and leaves nothing held")
        func newURLUnderTheKeyRepointsTheOnePlayer() throws {
            let pool = pool(size: 2)
            let video = showing(pool)
            video.show(VideoShowingSpec(url: url(0), key: "card"))
            let player = try #require(video.player)

            video.show(VideoShowingSpec(url: url(1), key: "card"))

            #expect(video.player === player)
            #expect((player.avPlayer.currentItem?.asset as? AVURLAsset)?.url == URL(string: url(1)))
            #expect(pool.heldKeys == ["card"])
            #expect(pool.livePlayerCount == 1, "no leftover player")
            video.close()
            #expect(pool.heldKeys.isEmpty)
        }

        // Guards `player.setVolume(spec.volume)` ahead of `setMuted` in `attemptBorrow` and the volume update in
        // `show`: the authored level is on the player from the start, independent of mute, so unmuting gives
        // that level and not the player's default 1; and a freed player that last played at another level
        // does not hand it to its next holder.
        @Test("the authored volume is the level after unmute, also on a reused player")
        func authoredVolumeSurvivesUnmute() throws {
            let pool = pool(size: 2)
            let video = showing(pool)
            video.show(VideoShowingSpec(url: url(0), key: "pip", muted: true, volume: 0.5, autoplay: false))
            let player = try #require(video.player)
            #expect(player.avPlayer.isMuted)
            #expect(player.avPlayer.volume == 0.5, "set while muted")

            video.show(VideoShowingSpec(url: url(0), key: "pip", muted: false, volume: 0.5, autoplay: false))
            #expect(!player.avPlayer.isMuted)
            #expect(player.avPlayer.volume == 0.5, "audible at the authored level")
            video.close()

            // A freed player that last played at 0.8 is taken over by a new holder authored at 0.25.
            let freed = pool.borrow(key: "story", url: URL(string: url(1))!, priority: .onScreen)
            freed.avPlayer.volume = 0.8
            pool.giveBack(key: "story", player: freed, priority: .onScreen)
            let second = showing(pool)
            second.show(VideoShowingSpec(url: url(2), key: "pip-2", muted: false, volume: 0.25, autoplay: false))

            #expect(second.player === freed, "the freed player was reused")
            #expect(freed.avPlayer.volume == 0.25)
            second.close()
        }

        // Guards `refreshState()`: the published state follows the showing (R1-04).
        @Test("state: pending, paused or playing from the rate, failed", .enabled(if: testkitAvailable, testkitSkipReason))
        func stateFollowsTheShowing() async throws {
            let pool = pool(size: 1)
            let holder = showing(pool)
            holder.show(VideoShowingSpec(url: movie, key: "a", autoplay: false))
            let held = try #require(holder.player)
            #expect(holder.state == .paused(held))
            holder.setPlaying(true)
            #expect(await waitUntilEngine { holder.state == .playing(held) })

            let invalid = showing(pool)
            invalid.show(VideoShowingSpec(url: "{{video}}", key: "c"))
            #expect(invalid.state == .failed(.invalidURL))
            holder.close()
            #expect(holder.state == .pending)
        }

        // Guards `lostPlayer` in `refreshState` (Android `Pending` / `Waiting`): `pending` is only before the
        // first borrow; once the showing had a player and is on its still without one (taken by another
        // holder, or its decoder was busy) it is `waiting`, until it borrows again or closes.
        // Fails if: `evicted` or the give-up in `decoderBusy` stops setting `lostPlayer` (`waiting` reads
        // `pending`), or `reset` stops clearing it (a closed showing reads `waiting`).
        @Test("state: pending before the first borrow, waiting after losing the player, until it borrows again or closes")
        func waitingIsTheStillAfterLosingThePlayer() throws {
            let pool = pool(size: 2)
            let video = showing(pool)
            #expect(video.state == .pending, "never borrowed")

            video.show(VideoShowingSpec(url: url(0), key: "shared", autoplay: false))
            let player = try #require(video.player)
            #expect(video.state == .paused(player))

            _ = pool.borrow(key: "shared", url: URL(string: url(1))!, priority: .onScreen)
            #expect(video.player == nil)
            #expect(video.state == .waiting, "its player was taken")

            video.setPlaying(true)
            let again = try #require(video.player, "shown again, it borrows")
            #expect(video.state == .paused(again) || video.state == .playing(again))

            video.videoPlayer(again, didFail: .decoderBusy, error: nil)
            #expect(video.player == nil)
            #expect(video.state == .waiting, "its decoder was busy and there was nothing to take")

            video.close()
            #expect(video.state == .pending, "closed: not waiting for anything")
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

        // SHOW-02
        // Guards the removed ceiling and queue in `attemptBorrow`: a second showing on a size-1 pool gets its
        // own player at once, and nothing waits.
        @Test("with no ceiling a second showing on a size-1 pool gets a player at once and none waits")
        func everyShowingGetsAPlayerAndNoneWaits() throws {
            let pool = pool(size: 1)
            let a = showing(pool), b = showing(pool)

            a.show(VideoShowingSpec(url: url(0), key: "a"))
            b.show(VideoShowingSpec(url: url(1), key: "b"))

            let first = try #require(a.player), second = try #require(b.player)
            #expect(first !== second)
            #expect(a.wantsPlaying && b.wantsPlaying)
            #expect(a.state != .waiting && b.state != .waiting)
            #expect(pool.heldKeys == ["a", "b"])
            a.close(); b.close()
        }

        // SHOW-03
        // Guards `self.wantsPlaying = playing` in `watchRate`: a pause or play from the native controls of a
        // Stage-2 video is the showing's play intent, so the intent follows what the user last did.
        @Test("a pause or play from the native controls is the play intent", .enabled(if: testkitAvailable, testkitSkipReason))
        func aControllerPauseIsThePlayIntent() async throws {
            let pool = pool(size: 1)
            let video = showing(pool)
            video.show(VideoShowingSpec(url: movie, key: "a", autoplay: true))
            let player = try #require(video.player)
            #expect(await waitUntilEngine { player.avPlayer.rate != 0 })
            #expect(video.wantsPlaying)

            player.avPlayer.pause()
            #expect(await waitUntilEngine { !video.wantsPlaying }, "the native pause is the intent")
            #expect(video.state == .paused(player))

            player.avPlayer.play()
            #expect(await waitUntilEngine { video.wantsPlaying }, "and so is the native play")
            video.close()
        }

        // SHOW-12
        // Guards `spec.startMs ?? idle` in `attemptBorrow`: a surface joining a held key with no startMs keeps
        // the playhead and seeks nowhere, and a remount that names startMs 0 restarts the player it reuses.
        @Test("a joining surface keeps the playhead; a remount with startMs 0 restarts", .enabled(if: testkitAvailable, testkitSkipReason))
        func startRulesForAJoinAndARemount() async throws {
            let pool = pool(size: 2)
            let first = showing(pool)
            first.show(VideoShowingSpec(url: movie, key: "k", autoplay: false, startMs: 2_000))
            let player = try #require(first.player)
            #expect(await waitUntilEngine { player.avPlayer.currentTime().seconds >= 1.9 }, "it started at startMs")

            let joined = showing(pool)
            joined.show(VideoShowingSpec(url: movie, key: "k", autoplay: false))
            #expect(joined.player === player)
            #expect(joined.pendingStartMs == nil, "no seek for a joining surface")
            try await Task.sleep(nanoseconds: 200_000_000)
            #expect(player.avPlayer.currentTime().seconds >= 1.9, "the playhead stayed")
            joined.close()
            first.close()

            let remount = showing(pool)
            remount.show(VideoShowingSpec(url: movie, key: "k", autoplay: false, startMs: 0))
            #expect(remount.player === player, "the freed player of this key and URL")
            #expect(await waitUntilEngine { player.avPlayer.currentTime().seconds < 0.5 }, "startMs 0 restarts it")
            remount.close()
        }

        // SHOW-25
        // Guards `player = nil` (with `lease = nil`) in `evicted()`: a showing evicted by a re-point, closing
        // later, gives back nothing, so it never frees the hold the new showing took on the same key.
        @Test("an old showing evicted by a re-point and closed later never frees the new showing's hold")
        func evictedShowingClosingLaterKeepsTheNewHold() {
            let pool = pool(size: 2)
            let old = showing(pool), new = showing(pool)
            old.show(VideoShowingSpec(url: url(0), key: "k"))
            new.show(VideoShowingSpec(url: url(1), key: "k"))
            #expect(old.player == nil, "the re-point evicted the old showing")
            #expect(pool.heldKeys == ["k"])

            old.close()

            #expect(pool.heldKeys == ["k"], "the new showing still holds the key")
            #expect(new.player != nil)
            #expect(pool.heldPlayer(for: "k") === new.player)
            new.close()
            #expect(pool.heldKeys.isEmpty)
        }

        // SHOW-26
        // Guards `player = nil` (with `lease = nil`) in `releaseLease`: closing a showing twice never gives back a hold a later
        // showing took on the same key, though it got the very same (reused) player.
        @Test("closing a showing twice never frees a later showing's hold on the reused player")
        func closingTwiceNeverFreesALaterShowingsHold() throws {
            let pool = pool(size: 2)
            let first = showing(pool)
            first.show(VideoShowingSpec(url: url(0), key: "k"))
            let player = try #require(first.player)
            first.close()
            let second = showing(pool)
            second.show(VideoShowingSpec(url: url(0), key: "k"))
            #expect(second.player === player, "the freed player was reused")

            first.close()

            #expect(pool.heldKeys == ["k"])
            #expect(pool.heldPlayer(for: "k") === second.player)
            second.close()
            #expect(pool.heldKeys.isEmpty)
        }

        // Guards `LeaseGuard`: a showing released without `close()` (its view never got
        // `onDisappear`) still gives its hold back; one that was closed is untouched.
        @Test("a showing deallocated while holding gives the hold back, with or without an own key")
        func deallocatedShowingGivesHoldBack() {
            let pool = pool(size: 3)
            var shared: VideoShowing? = showing(pool)
            shared?.show(VideoShowingSpec(url: url(0), key: "k", autoplay: false))
            var own: VideoShowing? = showing(pool)
            own?.show(VideoShowingSpec(url: url(1), key: nil, autoplay: false))
            #expect(pool.heldKeys.count == 2)
            shared = nil
            own = nil
            #expect(pool.heldKeys.isEmpty, "holds returned without close(), at once on the main thread")
        }

        @Test("a closed showing that is then deallocated does not give a second hold back")
        func closedShowingDeallocationIsNoOp() {
            let pool = pool(size: 3)
            var first: VideoShowing? = showing(pool)
            first?.show(VideoShowingSpec(url: url(0), key: "k", autoplay: false))
            let second = showing(pool)
            second.show(VideoShowingSpec(url: url(0), key: "k", autoplay: false))
            first?.close()
            first = nil
            #expect(pool.heldKeys == ["k"], "the second showing keeps its hold")
            second.close()
        }

        @Test("a showing deallocated, then another showing on the same key at a new url: the new hold is kept")
        func deallocatedThenRepointedKeepsNewHold() async {
            let pool = pool(size: 3)
            var first: VideoShowing? = showing(pool)
            first?.show(VideoShowingSpec(url: url(0), key: "k", autoplay: false))
            first = nil
            let second = showing(pool)
            second.show(VideoShowingSpec(url: url(1), key: "k", autoplay: false))
            // Lets any deferred give-back run before the check.
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(pool.heldKeys == ["k"])
            #expect(pool.heldPlayer(for: "k") === second.player, "the new holder still owns its player")
            second.close()
        }

        /// Off the main thread the give-back hops to the main actor; a key re-pointed meanwhile is
        /// the new holder's and must not be given back.
        @Test("a showing deallocated off the main thread does not end a hold taken before the hop")
        func offMainDeallocationDoesNotEndNewHold() async {
            let pool = pool(size: 3)
            let box = ShowingBox(showing(pool))
            box.showing?.show(VideoShowingSpec(url: url(0), key: "k", autoplay: false))
            // Blocking, not a suspension: the main actor must not run the hop before the re-point.
            dropOffMain(box)
            // The main actor has not run the hop yet: the key is re-pointed first.
            let second = showing(pool)
            second.show(VideoShowingSpec(url: url(1), key: "k", autoplay: false))
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(pool.heldKeys == ["k"])
            #expect(pool.heldPlayer(for: "k") === second.player, "the new holder still owns its player")
            second.close()
        }

        @Test("a showing off the main thread, never re-pointed, still gives its hold back")
        func offMainDeallocationGivesHoldBack() async {
            let pool = pool(size: 3)
            let box = ShowingBox(showing(pool))
            box.showing?.show(VideoShowingSpec(url: url(0), key: "k", autoplay: false))
            dropOffMain(box)
            #expect(await waitUntilEngine(timeout: 2) { pool.heldKeys.isEmpty }, "the hop gave the hold back")
        }

        @Test("a showing re-ranked up and then deallocated gives back at the new rank")
        func reRankedShowingDeallocationGivesHoldBack() {
            let pool = pool(size: 3)
            var video: VideoShowing? = showing(pool)
            video?.show(VideoShowingSpec(url: url(0), key: "a", priority: .viewerNext, autoplay: false))
            video?.show(VideoShowingSpec(url: url(0), key: "a", priority: .viewerPage, autoplay: false))
            video = nil
            #expect(pool.heldKeys.isEmpty, "a stale rank would be ignored by the pool and leak the hold")
        }
    }
}

/// Lets a test drop the last reference to a showing from another thread.
private final class ShowingBox: @unchecked Sendable {
    var showing: VideoShowing?
    init(_ showing: VideoShowing) { self.showing = showing }
}

/// Drops the box's showing on a real second thread (GCD's `sync` would run it on the caller) and
/// waits without suspending, so the main actor runs nothing meanwhile.
private func dropOffMain(_ box: ShowingBox) {
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        box.showing = nil
        done.signal()
    }
    thread.start()
    done.wait()
}
