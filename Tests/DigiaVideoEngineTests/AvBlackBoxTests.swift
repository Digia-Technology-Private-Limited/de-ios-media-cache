import AVFoundation
import Foundation
import Testing
import DigiaVideoEngine // STRICT BLACK-BOX: plain import ONLY, NEVER @testable import!

extension EngineTests {
    /// Strict black-box Tier 1 tests for `de-ios-media-cache` covering BOTH:
    /// - Round 1 (AV-03, AV-04, AV-05, AV-19) — expected GREEN on `feat/av-playback-lifecycle-fixes`
    /// - Round 2 (R-02A, R-02B, R-15, R-16, R-17, R-18) — expected RED (TDD red phase)
    ///
    /// Uses ONLY `public` DigiaVideoEngine APIs and public AVFoundation notifications.
    @MainActor
    @Suite("AV Black-Box Tests (R1 + R2)", .tags(.media, .unit))
    struct AvBlackBoxTests {
        private final class FakeSoundSessionPort: SoundSessionPort {
            var isOtherAudioPlaying: Bool
            private(set) var prepareAmbientCalls = 0
            private(set) var activatePlaybackCalls = 0
            private(set) var deactivatePlaybackCalls = 0

            init(isOtherAudioPlaying: Bool) {
                self.isOtherAudioPlaying = isOtherAudioPlaying
            }

            func prepareAmbient() { prepareAmbientCalls += 1 }
            func activatePlayback() { activatePlaybackCalls += 1 }
            func deactivatePlayback() { deactivatePlaybackCalls += 1 }
        }

        private let movie = EngineTestkit.workspaceURL()?
            .appendingPathComponent("testkit/mock-server/assets/movie.mp4").absoluteString ?? ""

        private func makePool(size: Int = 4, soundSessionPort: SoundSessionPort? = nil) -> VideoPlayerPool {
            VideoPlayerPool(maxPlayers: size, makeItem: { AVPlayerItem(url: $0) }, soundSessionPort: soundSessionPort)
        }

        private func postInterruptionBegan() {
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
        }

        private func postInterruptionEnded(shouldResume: Bool) {
            let options: AVAudioSession.InterruptionOptions = shouldResume ? [.shouldResume] : []
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                    AVAudioSessionInterruptionOptionKey: options.rawValue,
                ]
            )
        }

        // =====================================================================
        // ROUND 1 (GREEN baseline on feat/av-playback-lifecycle-fixes)
        // =====================================================================

        @Test("AV-03: external audio active stays ambient, starts muted, plays on, fires onMutedByOther; explicit user unmute activates playback", .enabled(if: testkitAvailable, testkitSkipReason))
        func av03_externalAudioActive_staysAmbientAndStartsMuted() async throws {
            let port = FakeSoundSessionPort(isOtherAudioPlaying: true)
            let pool = makePool(soundSessionPort: port)
            let a = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { a.close() }

            var mutedCallbacks = 0
            a.onMutedByOther = { mutedCallbacks += 1 }

            a.show(VideoShowingSpec(url: movie, key: "a", priority: .onScreen, loop: true, muted: false, autoplay: true))
            let player = try #require(a.player)
            #expect(await waitUntilEngine(timeout: 5) { mutedCallbacks == 1 && player.avPlayer.timeControlStatus == .playing })

            #expect(port.prepareAmbientCalls == 1, "AV-03: First borrow must prepare ambient audio session")
            #expect(port.activatePlaybackCalls == 0, "AV-03: Must NOT activate exclusive .playback while external audio is playing")
            #expect(!pool.sound.hasOwner, "AV-03: SoundOwner must remain unclaimed while external audio is active")
            #expect(player.avPlayer.isMuted, "AV-03: Autoplay video must start muted")
            #expect(player.avPlayer.timeControlStatus == .playing, "AV-03: Video must continue playing muted")
            #expect(mutedCallbacks == 1, "AV-03: onMutedByOther must fire once to sync mute UI")

            // Explicit user unmute takes audio session.
            player.setMuted(false)
            #expect(await waitUntilEngine(timeout: 2) { pool.sound.hasOwner && port.activatePlaybackCalls == 1 })
            #expect(!player.avPlayer.isMuted, "AV-03: Explicit user unmute must unmute player")

            a.close()
            #expect(port.deactivatePlaybackCalls == 1, "AV-03: Closing audible video must deactivate playback session")
        }

        @Test("AV-04: interruptionBegan mutes audible video and interruptionEnded(.shouldResume) does NOT auto-unmute", .enabled(if: testkitAvailable, testkitSkipReason))
        func av04_interruptionBeganAndEndedDoesNotAutoUnmute() async throws {
            let pool = makePool()
            let a = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { a.close() }

            var mutedCallbacks = 0
            a.onMutedByOther = { mutedCallbacks += 1 }

            a.show(VideoShowingSpec(url: movie, key: "a", priority: .onScreen, loop: true, muted: false, autoplay: true))
            let player = try #require(a.player)
            #expect(await waitUntilEngine(timeout: 5) { pool.sound.hasOwner && player.avPlayer.timeControlStatus == .playing })

            player.avPlayer.pause()
            postInterruptionBegan()
            #expect(await waitUntilEngine(timeout: 2) { player.avPlayer.isMuted && mutedCallbacks == 1 })
            #expect(await waitUntilEngine(timeout: 2) { player.avPlayer.timeControlStatus == .playing })

            postInterruptionEnded(shouldResume: true)
            _ = await waitUntilEngine(timeout: 0.2) { !player.avPlayer.isMuted }

            #expect(player.avPlayer.isMuted, "AV-04: Video must stay muted after interruptionEnded(.shouldResume)")
            #expect(player.avPlayer.timeControlStatus == .playing, "AV-04: Video continues playing muted")
        }

        @Test("AV-05: muted video paused by soft OS interruption resumes muted with zero onMutedByOther", .enabled(if: testkitAvailable, testkitSkipReason))
        func av05_mutedVideoResumesAfterSoftInterruptionBegan() async throws {
            let pool = makePool()
            let a = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { a.close() }

            var mutedCallbacks = 0
            a.onMutedByOther = { mutedCallbacks += 1 }

            a.show(VideoShowingSpec(url: movie, key: "a", priority: .onScreen, loop: true, muted: true, autoplay: true))
            let player = try #require(a.player)
            #expect(await waitUntilEngine(timeout: 5) { player.avPlayer.timeControlStatus == .playing })

            player.avPlayer.pause()
            postInterruptionBegan()
            #expect(await waitUntilEngine(timeout: 2) { player.avPlayer.timeControlStatus == .playing })

            #expect(player.avPlayer.isMuted, "AV-05: Muted video must stay muted")
            #expect(mutedCallbacks == 0, "AV-05: Already-muted video must not fire onMutedByOther")
        }

        @Test("AV-19: LIFO preemption pauses earlier video and auto-resumes it when newer video closes", .enabled(if: testkitAvailable, testkitSkipReason))
        func av19_lifoPreemptionAndAutoResume() async throws {
            let pool = makePool()
            let a = VideoShowing(pool: pool, spinnerDelay: 10)
            let b = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { b.close(); a.close() }

            a.show(VideoShowingSpec(url: movie, key: "a", priority: .onScreen, loop: true, muted: true, autoplay: true))
            let aPlayer = try #require(a.player)
            #expect(await waitUntilEngine(timeout: 5) { aPlayer.avPlayer.timeControlStatus == .playing })

            b.show(VideoShowingSpec(url: movie, key: "b", priority: .onScreen, loop: true, muted: true, autoplay: true))
            let bPlayer = try #require(b.player)
            #expect(await waitUntilEngine(timeout: 5) { bPlayer.avPlayer.timeControlStatus == .playing })
            #expect(aPlayer.avPlayer.timeControlStatus == .paused, "AV-19: Earlier video A must pause when B starts")

            b.close()
            #expect(
                await waitUntilEngine(timeout: 2) { aPlayer.avPlayer.timeControlStatus == .playing },
                "AV-19: Earlier video A must auto-resume when B closes"
            )
        }

        // =====================================================================
        // ROUND 2 (RED phase regressions on unmodified feat/av-playback-lifecycle-fixes)
        // =====================================================================

        @Test("R-02A: network stall recovery on B must not pop B off PlaybackOwner and resume A", .enabled(if: testkitAvailable, testkitSkipReason))
        func r02a_endNetworkStallRecoveryDoesNotPopBAndResumeA() async throws {
            let pool = makePool()
            let a = VideoShowing(pool: pool, spinnerDelay: 10, networkRetryDelay: 0.05)
            let b = VideoShowing(pool: pool, spinnerDelay: 10, networkRetryDelay: 0.05)
            defer { a.close(); b.close() }

            a.show(VideoShowingSpec(url: movie, key: "a", priority: .onScreen, loop: true, muted: true, autoplay: true))
            let aPlayer = try #require(a.player)
            #expect(await waitUntilEngine(timeout: 5) { aPlayer.avPlayer.timeControlStatus == .playing })

            b.show(VideoShowingSpec(url: movie, key: "b", priority: .onScreen, loop: true, muted: true, autoplay: true))
            let bPlayer = try #require(b.player)
            #expect(await waitUntilEngine(timeout: 5) { bPlayer.avPlayer.timeControlStatus == .playing })
            #expect(aPlayer.avPlayer.timeControlStatus == .paused)

            b.videoPlayer(bPlayer, didFail: .network, error: nil)
            #expect(await waitUntilEngine(timeout: 5) { b.player?.avPlayer.timeControlStatus == .playing })
            _ = await waitUntilEngine(timeout: 0.3) { aPlayer.avPlayer.timeControlStatus == .playing }

            #expect(
                aPlayer.avPlayer.timeControlStatus == .paused,
                "R-02A: Preempted video A must stay paused when B recovers from network stall (dual play detected!)"
            )
            #expect(
                a.state == .paused(aPlayer),
                "R-02A: Preempted showing A.state must remain .paused while B is active"
            )
        }

        @Test("R-02B: close() of USER-sound video releases sound before resuming preempted A (no spurious onMutedByOther)", .enabled(if: testkitAvailable, testkitSkipReason))
        func r02b_closeReleasesSoundBeforePlaybackResume_noSpuriousMutedByOther() async throws {
            let pool = makePool()
            let a = VideoShowing(pool: pool, spinnerDelay: 10)
            let b = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { a.close(); b.close() }

            var aMutedCount = 0
            a.onMutedByOther = { aMutedCount += 1 }

            a.show(VideoShowingSpec(url: movie, key: "a", priority: .onScreen, loop: true, muted: false, autoplay: true))
            #expect(await waitUntilEngine(timeout: 5) { pool.sound.hasOwner && a.player?.avPlayer.timeControlStatus == .playing && a.player?.isAudible == true })

            b.show(VideoShowingSpec(url: movie, key: "b", priority: .viewerPage, loop: true, muted: false, autoplay: true))
            #expect(await waitUntilEngine(timeout: 5) { pool.sound.hasOwner && b.player?.avPlayer.timeControlStatus == .playing && b.player?.isAudible == true })

            aMutedCount = 0
            b.close()
            _ = await waitUntilEngine(timeout: 0.5) { a.player?.avPlayer.timeControlStatus == .playing }

            #expect(aMutedCount == 0, "R-02B: Resumed video A must not receive spurious onMutedByOther on b.close()")
            #expect(a.player?.isAudible == true, "R-02B: Resumed video A must stay audible after b.close()")
        }

        @Test("R-15: userPause() releases sound before resuming preempted A (no spurious onMutedByOther)", .enabled(if: testkitAvailable, testkitSkipReason))
        func r15_applyPlayingFalseReleasesSoundBeforePlaybackResume_noSpuriousMutedByOther() async throws {
            let pool = makePool()
            let a = VideoShowing(pool: pool, spinnerDelay: 10)
            let b = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { a.close(); b.close() }

            var bMutedCount = 0
            b.onMutedByOther = { bMutedCount += 1 }

            a.show(VideoShowingSpec(url: movie, key: "a", priority: .onScreen, loop: true, muted: false, autoplay: true))
            #expect(await waitUntilEngine(timeout: 5) { pool.sound.hasOwner && a.player?.avPlayer.timeControlStatus == .playing && a.player?.isAudible == true })

            b.show(VideoShowingSpec(url: movie, key: "b", priority: .onScreen, loop: true, muted: false, autoplay: true))
            #expect(await waitUntilEngine(timeout: 5) { pool.sound.hasOwner && b.player?.avPlayer.timeControlStatus == .playing && b.player?.isAudible == true })

            bMutedCount = 0
            b.userPause()
            _ = await waitUntilEngine(timeout: 0.5) { a.player?.avPlayer.timeControlStatus == .playing }

            #expect(bMutedCount == 0, "R-15: User-paused B must not receive spurious onMutedByOther when A resumes")
            #expect(a.player?.isAudible == true, "R-15: Resumed A must cleanly take sound after B pauses")
        }

        @Test("R-16: open() reusing a warm ready player claims playback before syncing sound (no spurious onMutedByOther)", .enabled(if: testkitAvailable, testkitSkipReason))
        func r16_openWarmPlayerReuseClaimsPlaybackBeforeSyncSound() async throws {
            let pool = makePool()
            let a = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { a.close() }
            a.show(VideoShowingSpec(url: movie, key: "a", priority: .viewerPage, loop: true, muted: false, autoplay: true))
            #expect(await waitUntilEngine(timeout: 5) { pool.sound.hasOwner && a.player?.avPlayer.timeControlStatus == .playing && a.player?.isAudible == true })

            let prewarm = VideoShowing(pool: pool, spinnerDelay: 10)
            prewarm.show(VideoShowingSpec(url: movie, key: "b", priority: .onScreen, loop: true, muted: true, autoplay: false))
            let warmPlayer = try #require(prewarm.player)
            #expect(await waitUntilEngine(timeout: 5) { warmPlayer.hasAudioTrack })
            prewarm.close()

            let b = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { b.close() }
            var bMutedCount = 0
            b.onMutedByOther = { bMutedCount += 1 }

            b.show(VideoShowingSpec(url: movie, key: "b", priority: .onScreen, loop: true, muted: false, autoplay: true))
            #expect(b.player === warmPlayer, "B must reuse the warm ready player")
            #expect(await waitUntilEngine(timeout: 5) { b.player?.avPlayer.timeControlStatus == .playing })

            #expect(bMutedCount == 0, "R-16: B reusing warm player must claim playback before syncing sound — no spurious onMutedByOther")
            #expect(b.player?.isAudible == true, "R-16: B must remain audible after preempting A")
        }

        @Test("R-17: same-player handover swipe to page 2 and close must auto-resume railCard", .enabled(if: testkitAvailable, testkitSkipReason))
        func r17_samePlayerHandoverSwipeToPage2AndCloseResumesRailCard() async throws {
            let pool = makePool()
            let railCard = VideoShowing(pool: pool, spinnerDelay: 10)
            let storyPage1 = VideoShowing(pool: pool, spinnerDelay: 10)
            let storyPage2 = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { storyPage2.close(); storyPage1.close(); railCard.close() }

            railCard.show(VideoShowingSpec(url: movie, key: "story1", priority: .onScreen, loop: true, muted: true, autoplay: true))
            let sharedPlayer = try #require(railCard.player)
            #expect(await waitUntilEngine(timeout: 5) { sharedPlayer.avPlayer.timeControlStatus == .playing })

            storyPage1.show(VideoShowingSpec(url: movie, key: "story1", priority: .viewerPage, loop: true, muted: false, autoplay: true))
            #expect(storyPage1.player === sharedPlayer)

            storyPage2.show(VideoShowingSpec(url: movie, key: "story2", priority: .viewerPage, loop: true, muted: false, autoplay: true))
            #expect(await waitUntilEngine(timeout: 5) { storyPage2.player?.avPlayer.timeControlStatus == .playing })
            // Give watchRate KVO task a beat to settle while the shared player is paused.
            try? await Task.sleep(nanoseconds: 250_000_000)

            storyPage1.close()
            storyPage2.close()
            _ = await waitUntilEngine(timeout: 0.5) { sharedPlayer.avPlayer.timeControlStatus == .playing }

            #expect(
                sharedPlayer.avPlayer.timeControlStatus == .playing,
                "R-17: railCard must auto-resume after StoryViewer closes"
            )
            #expect(railCard.state == .playing(sharedPlayer), "R-17: railCard.state must return to .playing")
        }

        @Test("R-18: hard OS interruption re-pause resumes muted when interruption ends", .enabled(if: testkitAvailable, testkitSkipReason))
        func r18_interruptionBeganAndEndedResumesMutedVideo() async throws {
            let pool = makePool()
            let a = VideoShowing(pool: pool, spinnerDelay: 10)
            defer { a.close() }

            a.show(VideoShowingSpec(url: movie, key: "a", priority: .onScreen, loop: true, muted: true, autoplay: true))
            let player = try #require(a.player)
            #expect(await waitUntilEngine(timeout: 5) { player.avPlayer.timeControlStatus == .playing })

            // Simulate hard OS interruption under host non-mixable .playback via public notification:
            player.avPlayer.pause()
            postInterruptionBegan()
            // While interruption is still active, OS immediately re-pauses the player despite applyPlaying(true).
            player.avPlayer.pause()
            try? await Task.sleep(nanoseconds: 250_000_000)

            postInterruptionEnded(shouldResume: true)
            _ = await waitUntilEngine(timeout: 0.5) { player.avPlayer.timeControlStatus == .playing }

            #expect(
                player.avPlayer.timeControlStatus == .playing,
                "R-18: Muted video paused by hard OS interruption must resume when interruption ends"
            )
            #expect(player.avPlayer.isMuted, "R-18: Video must remain muted after interruption ends")
        }
    }
}
