import AVFoundation
import Foundation
import Testing

@testable import DigiaVideoEngine

// Scenario 3B: the Digia video that started playing last plays; the ones it preempted pause on a
// LIFO stack and resume when it lets go. The owner's rules run on fakes; the showing's part runs on
// a real pool with the Test Kit's movie, muted (or at volume 0.01).

@MainActor
private final class FakePlaybackClaimant: PlaybackClaimant {
    var playbackPlayer: DigiaVideoPlayer?
    var canResume = true
    private(set) var preempted = 0
    private(set) var resumed = 0
    func playbackPreempted(by newOwner: PlaybackClaimant) { preempted += 1 }
    func playbackResumed() -> Bool {
        resumed += 1
        return canResume
    }
}

extension EngineTests {
    @Suite("Playback owner", .tags(.media, .unit))
    @MainActor
    struct PlaybackOwnerTests {
        @Test("a claim preempts the previous top; its release resumes it; a lower release resumes nobody")
        func lifo() {
            let owner = PlaybackOwner()
            let a = FakePlaybackClaimant(), b = FakePlaybackClaimant(), c = FakePlaybackClaimant()
            owner.claim(a); owner.claim(b); owner.claim(c)
            #expect(a.preempted == 1 && b.preempted == 1 && c.preempted == 0)
            owner.release(b)
            #expect(a.resumed == 0 && c.resumed == 0, "a lower claimant leaving resumes nobody")
            owner.release(c)
            #expect(a.resumed == 1)
            #expect(owner.currentOwner === a)
        }

        @Test("claiming again while on top changes nothing; a claimant that cannot resume is skipped")
        func reclaimAndSkip() {
            let owner = PlaybackOwner()
            let a = FakePlaybackClaimant(), b = FakePlaybackClaimant(), c = FakePlaybackClaimant()
            owner.claim(a); owner.claim(b); owner.claim(b)
            #expect(a.preempted == 1)
            owner.claim(c)
            b.canResume = false
            owner.release(c)
            #expect(b.resumed == 1 && a.resumed == 1)
            #expect(owner.currentOwner === a)
        }

        @Test("a gone claimant is pruned")
        func weak() {
            let owner = PlaybackOwner()
            let a = FakePlaybackClaimant()
            var b: FakePlaybackClaimant? = FakePlaybackClaimant()
            owner.claim(a); owner.claim(b!)
            b = nil
            #expect(owner.currentOwner === a)
            owner.releaseAll()
            #expect(owner.currentOwner == nil)
        }
    }

    @Suite("Playback owner with showings", .tags(.media, .unit), .enabled(if: testkitAvailable, testkitSkipReason))
    @MainActor
    struct PlaybackOwnerShowingTests {
        private let movie = EngineTestkit.workspaceURL()?
            .appendingPathComponent("testkit/mock-server/assets/movie.mp4").absoluteString ?? ""

        private func pool() -> VideoPlayerPool {
            VideoPlayerPool(maxPlayers: 4, makeItem: { AVPlayerItem(url: $0) })
        }

        private func spec(_ key: String, autoplay: Bool = true, muted: Bool = true,
                          priority: PoolPriority = .onScreen) -> VideoShowingSpec {
            VideoShowingSpec(url: movie, key: key, priority: priority, loop: true, muted: muted, volume: 0.01, autoplay: autoplay)
        }

        private func showing(_ pool: VideoPlayerPool) -> VideoShowing { VideoShowing(pool: pool, spinnerDelay: 10) }

        private func plays(_ v: VideoShowing) -> Bool { (v.player?.avPlayer.rate ?? 0) > 0 }

        private func started(_ v: VideoShowing) async -> Bool { await waitUntilEngine { plays(v) } }

        private func seconds(_ v: VideoShowing) -> Double { v.player?.avPlayer.currentTime().seconds ?? 0 }

        @Test("1, 2: B starting pauses A; B closing resumes A where it paused, with its sound")
        func preemptAndResume() async throws {
            let pool = pool()
            let a = showing(pool), b = showing(pool)
            a.show(spec("a", muted: false))
            #expect(await started(a))
            #expect(await waitUntilEngine { a.ownsSound })
            b.show(spec("b"))
            #expect(await started(b))
            #expect(!plays(a), "A pauses, not merely mutes")
            #expect(a.wantsPlaying, "a preemption is not the user's pause")
            #expect(!a.ownsSound)
            let pausedAt = seconds(a)
            _ = await waitUntilEngine(timeout: 0.5) { false }
            #expect(a.wantsPlaying && !plays(a), "the rate observer keeps A's intent")

            b.close()
            #expect(await started(a), "A resumes")
            #expect(seconds(a) >= pausedAt - 0.05 && seconds(a) < pausedAt + 1, "from where it paused")
            #expect(await waitUntilEngine { a.ownsSound }, "and regains the sound")
            a.close()
        }

        @Test("3: a three-deep stack unwinds one at a time")
        func threeDeep() async throws {
            let pool = pool()
            let a = showing(pool), b = showing(pool), c = showing(pool)
            a.show(spec("a")); #expect(await started(a))
            b.show(spec("b")); #expect(await started(b))
            c.show(spec("c")); #expect(await started(c))
            #expect(!plays(a) && !plays(b))
            c.close()
            #expect(await started(b))
            #expect(!plays(a))
            b.close()
            #expect(await started(a))
            a.close()
        }

        @Test("4: a story page taking over a rail card's player does not pause it")
        func samePlayerHandover() async throws {
            let pool = pool()
            let card = showing(pool), page = showing(pool)
            card.show(spec("card")); #expect(await started(card))
            let player = try #require(card.player)
            page.show(spec("card", priority: .viewerPage))
            #expect(page.player === player)
            #expect(player.avPlayer.rate > 0, "no pause, not even for a turn")
            #expect(pool.playback.currentOwner != nil)
            _ = await waitUntilEngine(timeout: 0.3) { false }
            #expect(player.avPlayer.rate > 0)
            card.close(); page.close()
        }

        @Test("5: a preloaded showing (autoplay false) does not preempt A")
        func preloadDoesNotPreempt() async throws {
            let pool = pool()
            let a = showing(pool), b = showing(pool)
            a.show(spec("a")); #expect(await started(a))
            b.show(spec("b", autoplay: false))
            _ = await waitUntilEngine { b.player?.avPlayer.currentItem?.status == .readyToPlay }
            #expect(plays(a))
            #expect(!plays(b))
            _ = pool.borrow(key: "warm", url: URL(string: movie)!, priority: .viewerNext)
            #expect(plays(a), "a pool borrow is no claim")
            a.close(); b.close()
        }

        @Test("6: a plain re-show of the preempted A does not take the playback back")
        func reshowDoesNotPingPong() async throws {
            let pool = pool()
            let a = showing(pool), b = showing(pool)
            a.show(spec("a")); #expect(await started(a))
            b.show(spec("b")); #expect(await started(b))
            a.show(spec("a"))
            b.show(spec("b"))
            _ = await waitUntilEngine(timeout: 0.3) { false }
            #expect(!plays(a))
            #expect(plays(b))
            a.close(); b.close()
        }

        @Test("7: a preempted A that closes is not resumed when B closes")
        func closedWhilePreempted() async throws {
            let pool = pool()
            let a = showing(pool), b = showing(pool)
            a.show(spec("a")); #expect(await started(a))
            let aPlayer = try #require(a.player)
            b.show(spec("b")); #expect(await started(b))
            a.close()
            b.close()
            _ = await waitUntilEngine(timeout: 0.3) { false }
            #expect(aPlayer.avPlayer.rate == 0)
            #expect(a.player == nil)
            #expect(pool.playback.currentOwner == nil)
        }

        @Test("a user-paused A is not resumed when B closes")
        func userPausedStaysPaused() async throws {
            let pool = pool()
            let a = showing(pool), b = showing(pool)
            a.show(spec("a")); #expect(await started(a))
            a.userPause()
            b.show(spec("b")); #expect(await started(b))
            b.close()
            _ = await waitUntilEngine(timeout: 0.3) { false }
            #expect(!plays(a))
            a.close()
        }

        @Test("8: backgrounding B pauses it without resuming A; the foreground resumes only B")
        func backgroundKeepsTheStack() async throws {
            let pool = pool()
            let a = showing(pool), b = showing(pool)
            a.show(spec("a")); #expect(await started(a))
            b.show(spec("b")); #expect(await started(b))
            b.setAppActive(false); a.setAppActive(false)
            _ = await waitUntilEngine(timeout: 0.3) { false }
            #expect(!plays(a) && !plays(b))
            b.setAppActive(true); a.setAppActive(true)
            #expect(await started(b))
            _ = await waitUntilEngine(timeout: 0.3) { false }
            #expect(!plays(a))
            b.close()
            #expect(await started(a), "the stack survived the background")
            a.close()
        }

        @Test("9: userPlay on the preempted A takes the playback back and pauses B")
        func userPlayTakesBack() async throws {
            let pool = pool()
            let a = showing(pool), b = showing(pool)
            a.show(spec("a")); #expect(await started(a))
            b.show(spec("b")); #expect(await started(b))
            a.userPlay()
            #expect(await started(a))
            #expect(!plays(b))
            #expect(b.wantsPlaying)
            a.close()
            #expect(await started(b), "and B resumes when A leaves")
            b.close()
        }
    }
}
