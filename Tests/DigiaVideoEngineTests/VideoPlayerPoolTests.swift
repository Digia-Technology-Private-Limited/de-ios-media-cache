import AVFoundation
import Foundation
import Testing
import UIKit

@testable import DigiaVideoEngine

// The pool's rules on bare players, and on a local movie where a rule needs a ready item (idle
// release, remount, failure). What a surface passes to the engine is tested in the core.

extension EngineTests {
    @MainActor
    @Suite("VideoPlayerPool", .tags(.media, .unit))
    struct VideoPlayerPoolTests {
        private func pool(size: Int, time: FakeTime = FakeTime()) -> VideoPlayerPool {
            VideoPlayerPool(
                maxPlayers: size,
                clock: { time.now }, schedule: { time.schedule($0, $1) },
                makeItem: { AVPlayerItem(url: $0) })
        }

        private func url(_ name: String) -> URL { URL(string: "https://pool.test/\(name).mp4")! }

        /// A hand-wound clock and scheduler, so the 8 s park needs no waiting.
        final class FakeTime: @unchecked Sendable {
            var now: TimeInterval = 0
            private var tasks: [(due: TimeInterval, task: @MainActor () -> Void)] = []

            func schedule(_ delay: TimeInterval, _ task: @escaping @MainActor () -> Void) {
                tasks.append((now + delay, task))
            }

            @MainActor
            func advance(to time: TimeInterval) {
                while let next = tasks.filter({ $0.due <= time }).min(by: { $0.due < $1.due }) {
                    tasks.removeAll { $0.due == next.due }
                    now = next.due
                    next.task()
                }
                now = time
            }
        }

        // Guards the thresholds in `deviceClassFor` and the sizes in `maxPoolPlayers` (OD-1, OD-10): the
        // pool size per device class is a parity setting, so each boundary is pinned on both sides.
        @Test("the pool holds 2, 3 or 4 players by device memory, and 3 when memory is unknown")
        func poolSizePerDeviceClass() {
            let gib: UInt64 = 1_024 * 1_024 * 1_024
            func size(_ bytes: UInt64) -> Int { maxPoolPlayers(deviceClass: deviceClassFor(physicalMemoryBytes: bytes)) }

            #expect(size(0) == 3, "unknown is the middle class")
            #expect(size(2 * gib) == 2)
            #expect(size(4 * gib - 1) == 2)
            #expect(size(4 * gib) == 3)
            #expect(size(7 * gib - 1) == 3)
            #expect(size(7 * gib) == 4)
            #expect(size(16 * gib) == 4)
        }

        // Guards the removed ceiling in `borrow`: above the pool size every borrow of either stage gets
        // its own player and nobody is taken.
        @Test("with no ceiling every borrow gets a player and nobody is evicted")
        func everyBorrowIsServed() {
            let pool = pool(size: 1)
            var evicted = 0
            for (key, priority) in [("a", PoolPriority.onScreen), ("b", .onScreen), ("c", .viewerNext), ("d", .viewerPage), ("e", .onScreen)] {
                _ = pool.borrow(key: key, url: url(key), priority: priority)
                _ = pool.observeEviction(of: key) { evicted += 1 }
            }

            #expect(pool.livePlayerCount == 5)
            #expect(evicted == 0)
        }

        // Guards the paused-first sort key in `decoderBusyVictim`: a paused holder goes before an older
        // playing one, and within paused the least recently borrowed goes first.
        @Test("decoder busy takes the least recently borrowed paused holder before an older playing one")
        func decoderBusyTakesPausedFirst() throws {
            let pool = pool(size: 4)
            pool.borrow(key: "playing", url: url("a"), priority: .onScreen).avPlayer.play()
            _ = pool.borrow(key: "paused-old", url: url("b"), priority: .onScreen)
            _ = pool.borrow(key: "paused-new", url: url("c"), priority: .onScreen)
            let busy = pool.borrow(key: "busy", url: url("d"), priority: .onScreen)
            busy.avPlayer.play()
            var evicted: [String] = []
            for key in ["playing", "paused-old", "paused-new"] { _ = pool.observeEviction(of: key) { evicted.append(key) } }
            var reports: [(Int, Bool)] = []
            pool.onDecoderBusy = { reports.append(($0, $1)) }

            let fresh = try #require(pool.replaceForDecoderBusy(key: "busy", priority: .onScreen))

            #expect(evicted == ["paused-old"])
            #expect(fresh === busy)
            #expect(pool.heldKeys == ["playing", "paused-new", "busy"])
            #expect(reports.count == 1 && reports[0].0 == 4 && reports[0].1)
        }

        // Guards the `seq` order within the playing group in `decoderBusyVictim`, and `key` exclusion: the
        // borrower, though the oldest, is never its own victim.
        @Test("with only playing holders decoder busy takes the least recently borrowed, never itself")
        func decoderBusyTakesOldestPlayingNeverItself() throws {
            let pool = pool(size: 4)
            let busy = pool.borrow(key: "busy", url: url("z"), priority: .onScreen)
            for key in ["a", "b"] { pool.borrow(key: key, url: url(key), priority: .onScreen).avPlayer.play() }
            busy.avPlayer.play()
            var evicted: [String] = []
            for key in ["busy", "a", "b"] { _ = pool.observeEviction(of: key) { evicted.append(key) } }

            _ = try #require(pool.replaceForDecoderBusy(key: "busy", priority: .onScreen))

            #expect(evicted == ["a"])
        }

        // Guards `stage1 ||` in `decoderBusyVictim`: a Stage-2 borrower never takes a holder with a
        // Stage-1 hold (a rail borrow of the viewer's key included); with nothing else it gets nil.
        @Test("a Stage-2 decoder-busy borrower never takes a story page's player")
        func stageTwoNeverTakesStageOne() {
            let pool = pool(size: 4)
            _ = pool.borrow(key: "page", url: url("p"), priority: .viewerPage)
            _ = pool.borrow(key: "page", url: url("p"), priority: .onScreen)
            _ = pool.borrow(key: "next", url: url("n"), priority: .viewerNext)
            _ = pool.borrow(key: "busy", url: url("b"), priority: .onScreen)
            var evicted = 0
            for key in ["page", "next"] { _ = pool.observeEviction(of: key) { evicted += 1 } }
            var replaced: Bool?
            pool.onDecoderBusy = { replaced = $1 }

            #expect(pool.replaceForDecoderBusy(key: "busy", priority: .onScreen) == nil)

            #expect(evicted == 0)
            #expect(replaced == false)
            #expect(pool.heldKeys == ["page", "next", "busy"])
        }

        // Guards `!holds.contains(.viewerPage)` in `decoderBusyVictim`: no borrower, a neighbour page
        // included, takes the visible story page's player; it takes the Stage-2 holder instead.
        @Test("a neighbour page never takes the visible page's player")
        func neighbourNeverTakesVisiblePage() throws {
            let pool = pool(size: 4)
            _ = pool.borrow(key: "page", url: url("p"), priority: .viewerPage)
            _ = pool.borrow(key: "rail", url: url("r"), priority: .onScreen)
            _ = pool.borrow(key: "next", url: url("n"), priority: .viewerNext)
            var evicted: [String] = []
            for key in ["page", "rail"] { _ = pool.observeEviction(of: key) { evicted.append(key) } }

            _ = try #require(pool.replaceForDecoderBusy(key: "next", priority: .viewerNext))

            #expect(evicted == ["rail"])
            #expect(pool.heldKeys.contains("page"))
        }

        /// An item fixed at one status, so a holder reads as ready, still opening or failed.
        private final class StatusItem: AVPlayerItem {
            private let fixed: AVPlayerItem.Status
            init(_ status: AVPlayerItem.Status) {
                fixed = status
                super.init(asset: AVURLAsset(url: URL(string: "https://pool.test/status.mp4")!), automaticallyLoadedAssetKeys: nil)
            }
            override var status: AVPlayerItem.Status { fixed }
        }

        // Guards the item filter and `victimRank`'s ready key in `decoderBusyVictim` (device test v5,
        // bug 4): a holder with a failed item or none frees no decoder and is never taken; a ready one
        // goes before one still opening, and paused before playing among the ready.
        @Test("decoder busy takes ready paused, then ready playing, then opening, never failed or empty")
        func decoderBusyTakesOnlyHoldersWithADecoder() {
            let pool = pool(size: 8)
            func hold(_ key: String, _ status: AVPlayerItem.Status?, playing: Bool = false) {
                let player = pool.borrow(key: key, url: url(key), priority: .onScreen)
                player.avPlayer.replaceCurrentItem(with: status.map { StatusItem($0) })
                if playing { player.avPlayer.play() }
            }
            hold("failed", .failed)
            hold("empty", nil)
            hold("opening", .unknown)
            hold("ready-playing", .readyToPlay, playing: true)
            hold("ready-paused", .readyToPlay)
            _ = pool.borrow(key: "busy", url: url("busy"), priority: .onScreen)
            var evicted: [String] = []
            for key in ["failed", "empty", "opening", "ready-playing", "ready-paused"] {
                _ = pool.observeEviction(of: key) { evicted.append(key) }
            }

            for _ in 0..<4 { _ = pool.replaceForDecoderBusy(key: "busy", priority: .onScreen) }

            #expect(evicted == ["ready-paused", "ready-playing", "opening"])
            #expect(pool.heldKeys == ["failed", "empty", "busy"])
        }

        // Guards `priority != .viewerPage` and `victimRank`'s first key in `decoderBusyVictim` (device test
        // v5, bug 3): the newly visible page may take the page being left, which keeps its `viewerPage`
        // hold until the new page's first frame, but only after every other holder.
        @Test("the newly visible page takes the page being left, after every other holder")
        func newPageTakesThePageLeftLast() {
            let pool = pool(size: 4)
            _ = pool.borrow(key: "left", url: url("l"), priority: .viewerPage)
            _ = pool.borrow(key: "rail", url: url("r"), priority: .onScreen)
            _ = pool.borrow(key: "new", url: url("n"), priority: .viewerPage)
            var evicted: [String] = []
            for key in ["left", "rail"] { _ = pool.observeEviction(of: key) { evicted.append(key) } }

            _ = pool.replaceForDecoderBusy(key: "new", priority: .viewerPage)
            _ = pool.replaceForDecoderBusy(key: "new", priority: .viewerPage)

            #expect(evicted == ["rail", "left"])
            #expect(pool.heldKeys == ["new"])
        }

        // Guards `replace &&` in `replaceForDecoderBusy`: the prop off takes nobody, but still reports.
        @Test("replace false takes nobody's player")
        func replaceOffTakesNobody() {
            let pool = pool(size: 4)
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            _ = pool.borrow(key: "busy", url: url("b"), priority: .onScreen)
            var evicted = 0
            _ = pool.observeEviction(of: "a") { evicted += 1 }
            var reports = 0
            pool.onDecoderBusy = { _, _ in reports += 1 }

            #expect(pool.replaceForDecoderBusy(key: "busy", priority: .onScreen, replace: false) == nil)

            #expect(evicted == 0)
            #expect(reports == 1)
        }

        // Guards `replaceItem(of: holder.player…)` in `replaceForDecoderBusy`: the borrower keeps its player
        // object but gets a new item of its URL, so it opens a new decoder.
        @Test("a replacement gives the borrower a new item on the same player")
        func replacementGivesANewItem() throws {
            let pool = pool(size: 4)
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let busy = pool.borrow(key: "busy", url: url("b"), priority: .onScreen)
            let failedItem = busy.avPlayer.currentItem

            let fresh = try #require(pool.replaceForDecoderBusy(key: "busy", priority: .onScreen))

            #expect(fresh === busy)
            #expect(fresh.avPlayer.currentItem !== failedItem)
            #expect((fresh.avPlayer.currentItem?.asset as? AVURLAsset)?.url == url("b"))
        }

        // Guards `player.pause()` in `giveBack`.
        @Test("giving a player back pauses it")
        func giveBackPauses() throws {
            let pool = pool(size: 2)
            let player = pool.borrow(key: "k", url: url("a"), priority: .onScreen)
            player.avPlayer.play()
            #expect(player.avPlayer.rate > 0)

            pool.giveBack(key: "k", player: player, priority: .onScreen)

            #expect(player.avPlayer.rate == 0)
            #expect(pool.heldKeys.isEmpty)
        }

        private final class ResetCounter: DigiaVideoPlayerObserver {
            var resets = 0
            func videoPlayer(_ player: DigiaVideoPlayer, didResetTo url: URL?) { resets += 1 }
        }

        // Guards `removeAllObservers()` in `giveBack` (R1-01): the holder that gave the player back is
        // not told about the next holder's item.
        @Test("a holder that gave the player back gets none of the next holder's events")
        func giveBackDropsObservers() throws {
            let pool = pool(size: 1)
            let player = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let first = ResetCounter()
            player.add(observer: first)
            pool.giveBack(key: "a", player: player, priority: .onScreen)

            let next = pool.borrow(key: "b", url: url("b"), priority: .onScreen)

            #expect(next === player, "the free player is reused for the next key")
            #expect(first.resets == 0)
        }

        // Guards `owner` surviving `removeAllObservers()` in `giveBack`, and its clearing in `release()`
        // (R2-01): a drawer that lives as long as its player is told about a re-point made while nobody
        // holds it.
        @Test("the owner gets the reset of a re-point made after the last give-back, until release")
        func ownerOutlivesGiveBack() throws {
            let pool = pool(size: 1)
            let player = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let owner = ResetCounter()
            player.owner = owner
            pool.giveBack(key: "a", player: player, priority: .onScreen)

            let next = pool.borrow(key: "b", url: url("b"), priority: .onScreen)
            #expect(next === player)
            #expect(owner.resets == 1)

            player.release()
            #expect(player.owner == nil)
        }

        // Guards `parked` and `scheduleTrim` in `giveBack`, and the age check and reschedule in `trimParked`
        // (OD-24): an extra given back is kept, not destroyed; each is destroyed once it has been parked
        // 8 s, oldest first, and a younger one waits for its own 8 s.
        @Test("an extra player given back is parked, then destroyed 8 s later, each on its own clock")
        func extrasAreParkedThenDestroyed() throws {
            let time = FakeTime()
            let pool = pool(size: 1, time: time)
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let extra1 = pool.borrow(key: "b", url: url("b"), priority: .onScreen)
            let extra2 = pool.borrow(key: "c", url: url("c"), priority: .onScreen)

            pool.giveBack(key: "b", player: extra1, priority: .onScreen)
            #expect(extra1.avPlayer.currentItem != nil, "parked, not destroyed")
            time.advance(to: 5)
            pool.giveBack(key: "c", player: extra2, priority: .onScreen)
            time.advance(to: 7.9)
            #expect(pool.livePlayerCount == 3, "nothing is 8 s old yet")

            time.advance(to: 8)
            #expect(extra1.avPlayer.currentItem == nil, "the first extra is destroyed at 8 s")
            #expect(extra2.avPlayer.currentItem != nil, "the younger one waits")
            #expect(pool.livePlayerCount == 2)

            time.advance(to: 13)
            #expect(extra2.avPlayer.currentItem == nil)
            #expect(pool.livePlayerCount == 1, "back to the pool's size")
        }

        // Guards the free-player reuse in `borrow` for a parked extra (OD-24): a borrow within the park
        // makes no new player, and the reused one is not trimmed from under its holder.
        @Test("a parked extra is reused by the next borrow and survives the trim while held")
        func parkedExtraIsReused() throws {
            let time = FakeTime()
            let pool = pool(size: 1, time: time)
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let extra = pool.borrow(key: "b", url: url("b"), priority: .onScreen)
            pool.giveBack(key: "b", player: extra, priority: .onScreen)
            time.advance(to: 3)

            let reused = pool.borrow(key: "c", url: url("c"), priority: .onScreen)
            time.advance(to: 20)

            #expect(reused === extra)
            #expect(pool.livePlayerCount == 2)
            #expect(reused.avPlayer.currentItem != nil)
        }

        // Guards `onMemoryPressure` (OD-24, PL-11): idle players (free and parked) are destroyed, and so
        // are the players held only for story pages not on screen: the plan's neighbours and the page
        // just left, still at the visible-page rank until the new page's first frame. Their holders are
        // told. The page on screen (the latest `viewerPage` holder) and anything else held stay.
        // Fails if: the current page is not told apart by recency (`page` or `left` survives wrongly),
        // or only `viewerPrev` holds are taken (the left page and the next one stay, as in PL-11).
        @Test("memory pressure destroys idle players and the holds of story pages not on screen, and nothing else")
        func memoryPressureReleasesIdlePlayers() throws {
            let pool = pool(size: 2)
            let left = pool.borrow(key: "left", url: url("l"), priority: .viewerPage)
            _ = pool.borrow(key: "page", url: url("p"), priority: .viewerPage)
            _ = pool.borrow(key: "next", url: url("n"), priority: .viewerNext)
            let prev = pool.borrow(key: "prev", url: url("v"), priority: .viewerPrev)
            _ = pool.borrow(key: "shared", url: url("s"), priority: .viewerPrev)
            _ = pool.borrow(key: "shared", url: url("s"), priority: .onScreen)
            let idleA = pool.borrow(key: "idle-a", url: url("x"), priority: .onScreen)
            let idleB = pool.borrow(key: "idle-b", url: url("y"), priority: .onScreen)
            pool.giveBack(key: "idle-a", player: idleA, priority: .onScreen)
            pool.giveBack(key: "idle-b", player: idleB, priority: .onScreen)
            var told: Set<String> = []
            for key in ["left", "page", "prev", "shared", "next"] { _ = pool.observeEviction(of: key) { told.insert(key) } }

            pool.onMemoryPressure()

            #expect(pool.heldKeys == ["page", "shared"])
            #expect(told == ["left", "prev", "next"])
            #expect(prev.avPlayer.currentItem == nil && left.avPlayer.currentItem == nil)
            #expect(idleA.avPlayer.currentItem == nil && idleB.avPlayer.currentItem == nil)
            #expect(pool.livePlayerCount == 2)
        }

        // Guards `onBackground` and its wiring in `observeMemoryPressure`: a user who leaves for a moment
        // comes back to warm players. A free player lets go of its item (through `releaseItem`, so the
        // decoder is freed and the range cache stops) but stays, and so does the story's previous-page
        // hold; the next borrow of that key gets the same player back, resuming at the old playhead.
        // Fails if: `didEnterBackground` calls `onMemoryPressure` again, which destroys the player
        // (`back !== player`) and takes the previous-page hold (`told == 1`, no held key).
        @Test("entering the background keeps free players and the previous-page hold, and a borrow resumes", .enabled(if: testkitAvailable, testkitSkipReason))
        func backgroundKeepsWarmPlayers() async throws {
            var released: [AVPlayerItem] = []
            let pool = VideoPlayerPool(
                maxPlayers: 3, makeItem: { AVPlayerItem(url: $0) }, releaseItem: { released.append($0) })
            pool.observeMemoryPressure()
            let movie = try #require(movieFile)
            let player = pool.borrow(key: "card", url: movie, priority: .onScreen)
            let prev = pool.borrow(key: "prev", url: url("v"), priority: .viewerPrev)
            let item = try #require(player.avPlayer.currentItem)
            #expect(await seek(player, toSeconds: 3))
            pool.giveBack(key: "card", player: player, priority: .onScreen)
            var told = 0
            _ = pool.observeEviction(of: "prev") { told += 1 }

            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            #expect(await waitUntilEngine { player.avPlayer.currentItem == nil }, "the free player let go of its item")

            #expect(released == [item], "through releaseItem, so its requests are cancelled")
            #expect(pool.livePlayerCount == 2, "the free player stays")
            #expect(pool.heldKeys == ["prev"])
            #expect(told == 0, "the previous-page hold stays, and its holder is not told")
            #expect(prev.avPlayer.currentItem != nil)

            let back = pool.borrow(key: "card", url: movie, priority: .onScreen)
            #expect(back === player, "the warm player, not a new one")
            #expect(back.avPlayer.currentItem != nil, "with a new item")
            let resumeMs = try #require(pool.takeResumeMs(for: "card", player: back))
            #expect(abs(resumeMs - 3_000) <= 100, "at the playhead it was left at")
        }

        // Guards the memory-warning observer in `observeMemoryPressure`: a warning still takes everything
        // `onMemoryPressure` takes, unlike the background.
        // Fails if: `didReceiveMemoryWarning` calls `onBackground` instead: the free player stays and the
        // previous-page hold is kept.
        @Test("a memory warning destroys free players and the previous-page hold")
        func memoryWarningStillDestroys() async {
            let pool = pool(size: 3)
            pool.observeMemoryPressure()
            let free = pool.borrow(key: "free", url: url("f"), priority: .onScreen)
            _ = pool.borrow(key: "prev", url: url("v"), priority: .viewerPrev)
            pool.giveBack(key: "free", player: free, priority: .onScreen)
            var told = 0
            _ = pool.observeEviction(of: "prev") { told += 1 }

            NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            #expect(await waitUntilEngine { pool.livePlayerCount == 0 }, "the free player and the previous page's were destroyed")

            #expect(told == 1)
            #expect(pool.heldKeys.isEmpty)
        }

        /// A bare player parked at a fixed playhead, so the pool keeps it when it takes the player.
        private final class PlayheadPlayer: AVPlayer {
            override func currentTime() -> CMTime { CMTime(seconds: 5, preferredTimescale: 600) }
        }

        private func playheadPool(size: Int) -> VideoPlayerPool {
            VideoPlayerPool(
                maxPlayers: size, clock: { 0 }, schedule: { _, _ in },
                makeItem: { AVPlayerItem(url: $0) }, makePlayer: { DigiaVideoPlayer(player: PlayheadPlayer(playerItem: $0)) })
        }

        // Guards `evictedResume[key] = nil` in `evict` (R3-01, OD-22): a story page whose previous-page
        // hold memory pressure took starts from its own start when the user swipes back.
        @Test("a previous page taken by memory pressure does not resume when it is borrowed again")
        func memoryPressureKeepsNoPlayhead() {
            let pool = playheadPool(size: 2)
            _ = pool.borrow(key: "prev", url: url("v"), priority: .viewerPrev)
            pool.onMemoryPressure()

            let back = pool.borrow(key: "prev", url: url("v"), priority: .viewerPage)

            #expect(pool.takeKeptMs(for: "prev", player: back) == nil)
        }

        // Guards `evictedMs` in `borrow` (decision 2a): a video a replacement took resumes at its kept
        // playhead when it is shown again, with no wait in between.
        @Test("a taken video resumes at its kept playhead when borrowed again")
        func takenVideoResumesAtItsPlayhead() throws {
            let pool = playheadPool(size: 3)
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            _ = pool.borrow(key: "busy", url: url("b"), priority: .onScreen)
            _ = try #require(pool.replaceForDecoderBusy(key: "busy", priority: .onScreen))

            let back = pool.borrow(key: "a", url: url("a"), priority: .onScreen)

            #expect(pool.takeKeptMs(for: "a", player: back) == 5_000)
        }

        // Guards the `keptPlayheadLimit` cap on `evictedResume` in `take(_:of:)` (N8): kept playheads of keys
        // that are never shown again do not build up over a session.
        @Test("kept playheads of taken keys are capped")
        func keptPlayheadsAreCapped() throws {
            let pool = playheadPool(size: 2)
            for index in 0..<(VideoPlayerPool.keptPlayheadLimit + 3) {
                _ = pool.borrow(key: "card-\(index)", url: url("c\(index)"), priority: .onScreen)
                let busy = pool.borrow(key: "busy-\(index)", url: url("b\(index)"), priority: .onScreen)
                _ = try #require(pool.replaceForDecoderBusy(key: "busy-\(index)", priority: .onScreen))
                pool.giveBack(key: "busy-\(index)", player: busy, priority: .onScreen)
            }

            #expect(pool.keptPlayheadCount == VideoPlayerPool.keptPlayheadLimit)
        }

        // Guards `notifyEvicted(key)` after a re-point in `borrow` (OD-10, R2-06c).
        @Test("a borrow of a held key with another URL tells the other holders")
        func repointTellsTheOtherHolders() throws {
            let pool = pool(size: 2)
            let player = pool.borrow(key: "canvas", url: url("light"), priority: .onScreen)
            var told = 0
            _ = pool.observeEviction(of: "canvas") { told += 1 }

            let repointed = pool.borrow(key: "canvas", url: url("dark"), priority: .onScreen)

            #expect(repointed === player)
            #expect(told == 1)
            // The old holder's hold ended with the notice: the new holder's give-back frees it.
            pool.giveBack(key: "canvas", player: repointed, priority: .onScreen)
            #expect(pool.heldKeys.isEmpty)
        }

        // Guards the removals in `giveBack` and `removeEvictionObserver` (N8).
        @Test("bookkeeping stays bounded by the live players")
        func bookkeepingIsBounded() {
            let pool = pool(size: 2)
            for index in 0 ..< 50 {
                let key = "card-\(index)"
                let player = pool.borrow(key: key, url: url("v\(index % 7)"), priority: .onScreen)
                let observer = pool.observeEviction(of: key) {}
                pool.removeEvictionObserver(observer, for: key)
                pool.giveBack(key: key, player: player, priority: .onScreen)
            }

            #expect(pool.bookkeepingCount <= pool.maxPlayers)
        }

        private func itemURL(of player: DigiaVideoPlayer) -> URL? {
            (player.avPlayer.currentItem?.asset as? AVURLAsset)?.url
        }

        // POOL-01
        // Guards `replaceItem(of: reused.player.avPlayer, with: makeItem(url))` for `reused.url != url` in
        // `borrow`: a freed player handed to another key and URL is re-pointed to the new URL's item.
        @Test("a freed player is reused for another key and URL, re-pointed to the new URL's item")
        func reusesAFreePlayerByRepointing() {
            let pool = pool(size: 2)
            let first = pool.borrow(key: "a", url: url("one"), priority: .onScreen)
            pool.giveBack(key: "a", player: first, priority: .onScreen)

            let second = pool.borrow(key: "b", url: url("two"), priority: .onScreen)

            #expect(second === first)
            #expect(pool.livePlayerCount == 1, "no second player was made")
            #expect(itemURL(of: second) == url("two"))
        }

        // POOL-09
        // Guards the per-hold removal in `giveBack` (`holds.remove(at:)`) with `holds.allSatisfy` in
        // `decoderBusyVictim`: once the viewer gives its hold back while a tile still holds the key, the
        // key is Stage 2 again and a Stage-2 borrower can take it; a neighbour page's key is never taken.
        @Test("a key drops to Stage 2 when the viewer gives its hold back while a tile still holds it")
        func keyDropsToStageTwoWhenTheViewerGivesItBack() throws {
            let pool = pool(size: 4)
            let shared = pool.borrow(key: "story-1", url: url("s1"), priority: .viewerPage)
            _ = pool.borrow(key: "story-1", url: url("s1"), priority: .onScreen)
            _ = pool.borrow(key: "story-0", url: url("s0"), priority: .viewerPrev)
            pool.giveBack(key: "story-1", player: shared, priority: .viewerPage)
            _ = pool.borrow(key: "canvas", url: url("c"), priority: .onScreen)
            var evicted: [String] = []
            for key in ["story-0", "story-1"] { _ = pool.observeEviction(of: key) { evicted.append(key) } }

            _ = try #require(pool.replaceForDecoderBusy(key: "canvas", priority: .onScreen))

            #expect(evicted == ["story-1"])
            #expect(pool.heldKeys == ["story-0", "canvas"])
        }

        // POOL-17
        // Guards `free.lastIndex { $0.key == key && $0.url == url }` in `borrow`: when two keys are freed
        // and borrowed again, each gets the player that last played its key and URL, not the last freed.
        @Test("free-player reuse prefers the player that last played this key and URL")
        func freeReusePrefersThePlayerThatPlayedThisKeyAndUrl() {
            let pool = pool(size: 4)
            let a = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let b = pool.borrow(key: "b", url: url("b"), priority: .onScreen)
            let itemA = a.avPlayer.currentItem
            let itemB = b.avPlayer.currentItem
            // Freed b then a, so taking the last freed would hand "b" a's player.
            pool.giveBack(key: "b", player: b, priority: .onScreen)
            pool.giveBack(key: "a", player: a, priority: .onScreen)

            let bAgain = pool.borrow(key: "b", url: url("b"), priority: .onScreen)
            let aAgain = pool.borrow(key: "a", url: url("a"), priority: .onScreen)

            #expect(bAgain === b)
            #expect(aAgain === a)
            #expect(bAgain.avPlayer.currentItem === itemB && aAgain.avPlayer.currentItem === itemA, "nothing re-pointed")
        }

        // POOL-25
        // Guards `release()`: it destroys every held and every free player, forgets the holders so a later
        // give-back is a no-op, and the next borrow gets a new player.
        @Test("release destroys every held and free player; later give-backs are silent; the next borrow is fresh")
        func releaseDestroysAllAndLaterGiveBacksAreSilent() {
            let pool = pool(size: 4)
            let held = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let freed = pool.borrow(key: "b", url: url("b"), priority: .onScreen)
            pool.giveBack(key: "b", player: freed, priority: .onScreen)

            pool.release()

            #expect(held.avPlayer.currentItem == nil)
            #expect(freed.avPlayer.currentItem == nil)
            pool.giveBack(key: "a", player: held, priority: .onScreen)
            #expect(pool.livePlayerCount == 0, "the late give-back put nothing back in the free list")
            let fresh = pool.borrow(key: "c", url: url("c"), priority: .onScreen)
            #expect(fresh !== held && fresh !== freed)
            #expect(pool.livePlayerCount == 1)
        }

        // POOL-28
        // Guards `guard holder.holds.isEmpty else { ... return }` in `giveBack`: a key with two holds is
        // freed only when the last hold gives back, and stays playing until then.
        @Test("a key with two holds is freed only when the last hold gives back")
        func aKeyWithTwoHoldsIsFreedOnTheLastGiveBack() {
            let pool = pool(size: 2)
            let first = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let share = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            #expect(share === first)
            first.avPlayer.play()

            pool.giveBack(key: "a", player: share, priority: .onScreen)
            #expect(pool.heldKeys == ["a"])
            #expect(first.avPlayer.rate > 0, "the other hold still plays")

            pool.giveBack(key: "a", player: first, priority: .onScreen)
            #expect(pool.heldKeys.isEmpty)
            #expect(first.avPlayer.rate == 0)
        }

        // POOL-29
        // Guards `holder.player === player` in `giveBack`: a give-back by a player that no longer holds the
        // key (taken by a replacement, the key then borrowed again on another player) frees nothing.
        @Test("a stale give-back by a player that no longer holds the key frees nothing")
        func aStaleGiveBackFreesNothing() throws {
            let pool = pool(size: 1)
            let victim = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            _ = pool.borrow(key: "b", url: url("b"), priority: .viewerPage)
            let busy = try #require(pool.replaceForDecoderBusy(key: "b", priority: .viewerPage))
            pool.giveBack(key: "b", player: busy, priority: .viewerPage)
            // The taken key is borrowed again, on the freed player.
            let renewed = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            #expect(renewed !== victim)
            renewed.avPlayer.play()

            pool.giveBack(key: "a", player: victim, priority: .onScreen)

            #expect(pool.heldKeys == ["a"])
            #expect(pool.heldPlayer(for: "a") === renewed)
            #expect(renewed.avPlayer.rate > 0, "the stale give-back did not pause the new holder's player")
            #expect(pool.livePlayerCount == 1)
        }

        // POOL-30
        // Guards the `holders[key]` lookup in `giveBack` that a first give-back clears: a second give-back of
        // a hold already given back is a no-op, so the player is never in the free list twice.
        @Test("a second give-back of a hold already given back is a no-op; two borrows never share one player")
        func aSecondGiveBackNeverPutsAPlayerInTheFreeListTwice() {
            let pool = pool(size: 4)
            let player = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            pool.giveBack(key: "a", player: player, priority: .onScreen)

            pool.giveBack(key: "a", player: player, priority: .onScreen)

            let b = pool.borrow(key: "b", url: url("b"), priority: .onScreen)
            let c = pool.borrow(key: "c", url: url("c"), priority: .onScreen)
            #expect(b === player)
            #expect(c !== b, "the second borrow got its own player, not the one b holds")
            #expect(pool.livePlayerCount == 2)
        }

        // MARK: Idle, remount and failure with a real item

        private let movieFile = EngineTestkit.workspaceURL()?
            .appendingPathComponent("testkit/mock-server/assets/movie.mp4")

        /// Seeks `player` to `seconds` and waits for the seek to land, on an item that is ready.
        private func seek(_ player: DigiaVideoPlayer, toSeconds seconds: Double) async -> Bool {
            guard await waitUntilEngine(condition: { player.avPlayer.currentItem?.status == .readyToPlay }) else { return false }
            var landed = false
            player.avPlayer.seek(
                to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero
            ) { _ in landed = true }
            return await waitUntilEngine { landed }
        }

        // Guards the `replaceItem(of: free[index].player, with: nil)` pass in `trimParked` and the
        // `releaseItem(old)` in `replaceItem`: a player nobody holds, though within the pool's size, lets
        // go of its item once idle 8 s, through `releaseItem`, so the range cache stops downloading a
        // file nobody shows. Not before 8 s: a remount in between gets the item back.
        @Test("a player given back is let go of its item after 8 s idle, through releaseItem")
        func idlePlayerReleasesItsItem() throws {
            let time = FakeTime()
            var released: [AVPlayerItem] = []
            let pool = VideoPlayerPool(
                maxPlayers: 2, clock: { time.now }, schedule: { time.schedule($0, $1) },
                makeItem: { AVPlayerItem(url: $0) }, releaseItem: { released.append($0) })
            let player = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let item = try #require(player.avPlayer.currentItem)
            pool.giveBack(key: "a", player: player, priority: .onScreen)

            time.advance(to: VideoPlayerPool.parkSeconds - 0.1)
            #expect(player.avPlayer.currentItem === item, "kept for a remount")
            #expect(released.isEmpty)

            time.advance(to: VideoPlayerPool.parkSeconds)
            #expect(player.avPlayer.currentItem == nil, "the idle item was let go")
            #expect(released == [item], "and handed to releaseItem, so its requests are cancelled")
            #expect(pool.livePlayerCount == 1, "the player itself stays for the next borrow")
        }

        // Guards `if reused.url == url, reused.key == key, !reused.finished { resumeMs = reused.resumeMs }`
        // in `borrow` and the playhead saved in `trimParked`: a player whose idle item was let go gets a
        // new one, which must resume at the old playhead and not restart at 0 (N2 past the 8 s).
        @Test("a remount after the idle item was let go resumes at the old playhead", .enabled(if: testkitAvailable, testkitSkipReason))
        func remountAfterIdleResumes() async throws {
            let time = FakeTime()
            let pool = pool(size: 2, time: time)
            let movie = try #require(movieFile)
            let player = pool.borrow(key: "card", url: movie, priority: .onScreen)
            #expect(await seek(player, toSeconds: 3))
            pool.giveBack(key: "card", player: player, priority: .onScreen)
            time.advance(to: VideoPlayerPool.parkSeconds)
            #expect(player.avPlayer.currentItem == nil, "the idle item was let go")

            let back = pool.borrow(key: "card", url: movie, priority: .onScreen)

            #expect(back === player)
            #expect(back.avPlayer.currentItem != nil, "a new item")
            let resumeMs = try #require(pool.takeResumeMs(for: "card", player: back))
            #expect(abs(resumeMs - 3_000) <= 100)
            #expect(pool.takeResumeMs(for: "card", player: back) == nil, "taken once")
        }

        // Guards the `reused.key != key || reused.finished` restart check in `borrow` (N2): a remount of
        // the same key and URL within the park gets the same player and item where they were, not
        // restarted. The same file under another key restarts.
        @Test("a remount with the same key and URL resumes at its playhead; another key restarts", .enabled(if: testkitAvailable, testkitSkipReason))
        func remountResumesAtThePlayhead() async throws {
            let pool = pool(size: 2)
            let movie = try #require(movieFile)
            let player = pool.borrow(key: "card", url: movie, priority: .onScreen)
            let item = player.avPlayer.currentItem
            #expect(await seek(player, toSeconds: 3))
            pool.giveBack(key: "card", player: player, priority: .onScreen)

            let back = pool.borrow(key: "card", url: movie, priority: .onScreen)
            #expect(back === player)
            #expect(back.avPlayer.currentItem === item, "no new item")
            #expect(abs(back.avPlayer.currentTime().seconds - 3) < 0.1, "not restarted")
            #expect(pool.takeResumeMs(for: "card", player: back) == nil, "nothing to resume: it never stopped")

            pool.giveBack(key: "card", player: back, priority: .onScreen)
            let other = pool.borrow(key: "other-card", url: movie, priority: .onScreen)
            #expect(other === player)
            #expect(await waitUntilEngine { other.avPlayer.currentTime().seconds < 0.5 }, "the same file under another key restarts")
        }

        // POOL-13
        // Guards `finished: Self.isFinished(...)` in `giveBack` with `reused.finished` in `borrow`: a showing
        // given back within `finishedWithin` of its end restarts on its next borrow, and a finished one
        // whose idle item was let go resumes at no playhead (`!reused.finished`), not into the end card.
        @Test("a showing given back near its end records no resume: a revisit restarts", .enabled(if: testkitAvailable, testkitSkipReason))
        func giveBackNearTheEndRecordsNoResume() async throws {
            let time = FakeTime()
            let pool = pool(size: 2, time: time)
            let movie = try #require(movieFile)
            let player = pool.borrow(key: "card", url: movie, priority: .onScreen)
            #expect(await waitUntilEngine { player.avPlayer.currentItem?.status == .readyToPlay })
            let nearEnd = try #require(player.avPlayer.currentItem?.duration.seconds) - 0.2
            #expect(await seek(player, toSeconds: nearEnd))
            pool.giveBack(key: "card", player: player, priority: .onScreen)

            let back = pool.borrow(key: "card", url: movie, priority: .onScreen)
            #expect(back === player)
            #expect(await waitUntilEngine { back.avPlayer.currentTime().seconds < 0.5 }, "a finished showing restarts")

            #expect(await seek(back, toSeconds: nearEnd))
            pool.giveBack(key: "card", player: back, priority: .onScreen)
            time.advance(to: VideoPlayerPool.parkSeconds)
            #expect(back.avPlayer.currentItem == nil, "the idle item was let go")
            let again = pool.borrow(key: "card", url: movie, priority: .onScreen)
            #expect(pool.takeResumeMs(for: "card", player: again) == nil, "a finished showing has no playhead to resume")
        }

        // Guards the `hasFailed` checks in `borrow` (R2-02): an AVPlayerItem never recovers, so a player
        // whose item failed gets a new item before the next holder, whether it was given back or is
        // still held by another hold.
        @Test("a borrow never inherits a failed item")
        func failedItemIsReplacedOnBorrow() async throws {
            let pool = pool(size: 2)
            let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).mp4")
            let player = pool.borrow(key: "card", url: missing, priority: .onScreen)
            let failed = try #require(player.avPlayer.currentItem)
            #expect(await waitUntilEngine { failed.status == .failed })
            pool.giveBack(key: "card", player: player, priority: .onScreen)

            let back = pool.borrow(key: "card", url: missing, priority: .onScreen)
            #expect(back === player)
            #expect(back.avPlayer.currentItem !== failed, "a new item, not the failed one")
            let second = try #require(back.avPlayer.currentItem)
            #expect(await waitUntilEngine { second.status == .failed })

            let shared = pool.borrow(key: "card", url: missing, priority: .viewerPage)
            #expect(shared === player)
            #expect(shared.avPlayer.currentItem !== second, "a second hold of a failed key retries too")
        }
    }
}

// MARK: - Shared pool cases

/// The Test Kit's pool decision table (`testkit/contracts/video-pool-cases.json`), run against the real
/// pool with bare players, and every core's same expectations
/// (`testkit/contracts/video-pool.md`).
private enum VideoPoolCases {
    nonisolated(unsafe) static let file: [String: Any]? = EngineTestkit.workspaceURL()
        .flatMap { try? Data(contentsOf: $0.appendingPathComponent("testkit/contracts/video-pool-cases.json")) }
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    static var cases: [[String: Any]] { file?["cases"] as? [[String: Any]] ?? [] }
    static var ids: [String] { cases.compactMap { $0["id"] as? String } }
}

extension EngineTests {
    @MainActor
    @Suite("Video pool cases", .tags(.media, .unit), .enabled(if: testkitAvailable, testkitSkipReason))
    struct VideoPoolCasesTests {
        private static func rank(_ name: String) -> PoolPriority {
            switch name {
            case "viewerPage": .viewerPage
            case "viewerNext": .viewerNext
            case "viewerPrev": .viewerPrev
            default: .onScreen
            }
        }

        /// The contract's P5 wire value of a failure.
        private static func wire(_ failure: VideoShowingFailure) -> String {
            switch failure {
            case .invalidURL: "invalid_url"
            case let .player(.http(status)): (400..<500).contains(status) ? "http_4xx" : "http_5xx"
            case .player(.decode): "decode"
            case .player(.network): "network"
            case .player(.decoderBusy): "decoder_busy"
            }
        }

        /// The failure a `fail` step stands for.
        private static func failure(_ step: [String: Any]) -> VideoShowingFailure? {
            switch step["failure"] as? String {
            case "invalid_url": .invalidURL
            case "http_4xx", "http_5xx": .player(.http(step["status"] as? Int ?? 500))
            case "decode": .player(.decode)
            case "network": .player(.network)
            default: nil
            }
        }

        @Test("every Test Kit pool case passes", arguments: VideoPoolCases.ids)
        func poolCase(_ id: String) async throws {
            let defaults = try #require(VideoPoolCases.file?["defaults"] as? [String: Any])
            let entry = try #require(VideoPoolCases.cases.first { $0["id"] as? String == id })
            if entry["level"] as? String == "showing" {
                try await showingCase(id, entry: entry)
                return
            }
            let poolConfig = (entry["pool"] ?? defaults["pool"]) as? [String: Int] ?? [:]
            // A player opened while this many keys are held already fails with decoder busy.
            let capacity = poolConfig["decoderCapacity"] ?? 3
            let playheadMs = poolConfig["playheadMs"]
            var playerIds: [ObjectIdentifier: String] = [:]
            var evicted: [String] = []
            var observed: Set<String> = []
            // Every item the pool makes is a load; the url a key was last borrowed under is what a
            // `fail` step reports.
            var loads = 0
            var urls: [String: URL] = [:]
            let pool = VideoPlayerPool(
                maxPlayers: poolConfig["size"] ?? 3,
                clock: { 0 }, schedule: { _, _ in },
                makeItem: { loads += 1; return FailableItem(url: $0) },
                makePlayer: { item in
                    let player: AVPlayer = playheadMs.map { FixedPlayheadPlayer(playerItem: item, ms: $0) } ?? AVPlayer(playerItem: item)
                    playerIds[ObjectIdentifier(player)] = "p\(playerIds.count + 1)"
                    return DigiaVideoPlayer(player: player)
                })

            for (index, step) in (entry["steps"] as? [[String: Any]] ?? []).enumerated() {
                let op = step["op"] as? String ?? ""
                let key = step["key"] as? String ?? ""
                let at = "\(id) step \(index) \(op) \(key)"
                let rank = Self.rank(step["rank"] as? String ?? defaults["rank"] as? String ?? "onScreen")
                let wantsPlay = step["wantsPlay"] as? Bool ?? defaults["wantsPlay"] as? Bool ?? true
                let template = defaults["url"] as? String ?? "https://pool.test/{key}.mp4"
                let url = try #require(URL(string: step["url"] as? String ?? template.replacingOccurrences(of: "{key}", with: key)))
                let expect = step["expect"] as? [String: Any] ?? [:]
                evicted = []
                switch op {
                case "borrow":
                    if observed.insert(key).inserted { _ = pool.observeEviction(of: key) { evicted.append(key) } }
                    urls[key] = url
                    let opensDecoder = pool.heldPlayer(for: key) == nil
                    let busy = opensDecoder && pool.heldKeys.count >= capacity
                    var player: DigiaVideoPlayer?
                    var refused: VideoShowingFailure?
                    if step["optIn"] as? Bool == true {
                        switch pool.borrowUnlessKnownFailed(key: key, url: url, priority: rank) {
                        case let .success(granted): player = granted
                        case let .failure(known): refused = known
                        }
                    } else {
                        player = pool.borrow(key: key, url: url, priority: rank)
                    }
                    let resumeMs = player.flatMap { p in [pool.takeKeptMs(for: key, player: p), pool.takeResumeMs(for: key, player: p)].compactMap { $0 }.first }
                    var result = refused == nil ? "granted" : "failed"
                    if busy, let failed = player {
                        // The showing's decoder-busy path: replace by its prop, else give the hold back.
                        let replace = step["replaceOnDecoderBusy"] as? Bool ?? true
                        player = pool.replaceForDecoderBusy(key: key, priority: rank, replace: replace)
                        if player == nil { pool.giveBack(key: key, player: failed, priority: rank) }
                        result = player == nil ? "still" : "replaced"
                    }
                    if wantsPlay { player?.avPlayer.play() } else { player?.avPlayer.pause() }
                    if let expected = expect["result"] as? String { #expect(result == expected, "\(at)") }
                    if let expected = expect["failure"] as? String {
                        #expect(refused.map(Self.wire) == expected, "\(at) failure")
                    }
                    if let id = expect["player"] as? String {
                        #expect(player.flatMap { playerIds[ObjectIdentifier($0.avPlayer)] } == id, "\(at)")
                    }
                    if let expected = expect["resumeMs"] as? Int { #expect(resumeMs == Int64(expected), "\(at) resumeMs") }
                case "giveBack":
                    let player = try #require(pool.heldPlayer(for: key), "\(at)")
                    pool.giveBack(key: key, player: player, priority: rank)
                case "reRank":
                    let player = try #require(pool.heldPlayer(for: key), "\(at)")
                    let moved = pool.reRank(
                        key: key, player: player, from: Self.rank(step["from"] as? String ?? ""),
                        to: Self.rank(step["to"] as? String ?? ""))
                    if let expected = expect["moved"] as? Bool { #expect(moved == expected, "\(at) moved") }
                    if let id = expect["player"] as? String {
                        #expect(pool.heldPlayer(for: key).flatMap { playerIds[ObjectIdentifier($0.avPlayer)] } == id, "\(at)")
                    }
                case "fail":
                    // What a showing does when its player's item failed: the item reads as failed, so
                    // the next borrow retries it, and the failure goes to the pool's record.
                    let player = try #require(pool.heldPlayer(for: key), "\(at)")
                    (player.avPlayer.currentItem as? FailableItem)?.failed = true
                    let failure = try #require(Self.failure(step), "\(at) unknown failure")
                    pool.recordFailure(failure, for: try #require(urls[key], "\(at)"))
                case "setWantsPlay":
                    let player = try #require(pool.heldPlayer(for: key), "\(at)")
                    if wantsPlay { player.avPlayer.play() } else { player.avPlayer.pause() }
                case "memoryPressure":
                    pool.onMemoryPressure()
                case "turn":
                    // A turn of the main queue: nothing is queued, so nothing is woken (`woken: []` holds).
                    break
                case "check":
                    if let held = expect["held"] as? Int { #expect(pool.heldKeys.count == held, "\(at) held") }
                    if let live = expect["live"] as? Int { #expect(pool.livePlayerCount == live, "\(at) live") }
                    if let expected = expect["loads"] as? Int { #expect(loads == expected, "\(at) loads") }
                default:
                    Issue.record("unknown op \(op) in \(at)")
                }
                if let expected = expect["evicted"] as? [String], op != "check" {
                    #expect(evicted.sorted() == expected.sorted(), "\(at) evicted")
                }
            }
        }

        /// The one case that runs on showings: the re-assert rule lives in `VideoShowing.show`. Each
        /// key is a showing of the Test Kit's movie (it has a sound track) at volume 0.01, opened
        /// paused as a plan's neighbour is. `driverMute` is the story plan driver itself taking the
        /// player over (`StoryPlanDriver.update`, which pauses and mutes it), then un-looping it, which
        /// is what the case says the driver does (the Android driver does; this one never wrote the
        /// loop, so the un-loop is the harness's). `reRank` is `show` with the new rank and autoplay
        /// on: the page plays.
        private func showingCase(_ id: String, entry: [String: Any]) async throws {
            let movie = try #require(EngineTestkit.workspaceURL()?
                .appendingPathComponent("testkit/mock-server/assets/movie.mp4").absoluteString)
            let pool = VideoPlayerPool(maxPlayers: 3, makeItem: { AVPlayerItem(url: $0) })
            var showings: [String: VideoShowing] = [:]
            var specs: [String: VideoShowingSpec] = [:]
            var drivers: [String: StoryPlanDriver] = [:]
            defer {
                showings.values.forEach { $0.close() }
                drivers.values.forEach { $0.cancelAll() }
            }

            for (index, step) in (entry["steps"] as? [[String: Any]] ?? []).enumerated() {
                let op = step["op"] as? String ?? ""
                let key = step["key"] as? String ?? ""
                let at = "\(id) step \(index) \(op) \(key)"
                let expect = step["expect"] as? [String: Any] ?? [:]
                switch op {
                case "openShowing":
                    let authored = step["spec"] as? [String: Any] ?? [:]
                    let spec = VideoShowingSpec(
                        url: movie, key: key, priority: Self.rank(step["rank"] as? String ?? "onScreen"),
                        loop: authored["loop"] as? Bool ?? false, muted: authored["muted"] as? Bool ?? true,
                        volume: 0.01, autoplay: false, hasStill: true)
                    let showing = VideoShowing(pool: pool, spinnerDelay: 10)
                    showing.show(spec)
                    showings[key] = showing
                    specs[key] = spec
                    #expect((showing.player != nil ? "granted" : "failed") == (expect["result"] as? String ?? "granted"), "\(at)")
                case "driverMute":
                    let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
                    drivers[key] = driver
                    driver.update(
                        actions: [.player(index: 0, priority: .viewerNext)],
                        urlOf: { _ in movie }, isVideoOf: { _ in true }, keyOf: { _ in key })
                    showings[key]?.player?.setLooping(false)
                case "reRank":
                    let showing = try #require(showings[key], "\(at)")
                    var spec = try #require(specs[key], "\(at)")
                    // The sound claim needs the item's tracks, known once it is ready.
                    #expect(await waitUntilEngine { showing.player?.hasAudioTrack == true }, "\(at) item ready")
                    spec.priority = Self.rank(step["to"] as? String ?? "")
                    spec.autoplay = true
                    specs[key] = spec
                    showing.show(spec)
                    if let moved = expect["moved"] as? Bool {
                        #expect((pool.priority(of: key) == spec.priority) == moved, "\(at) moved")
                    }
                case "check":
                    let showing = try #require(showings[key], "\(at)")
                    // A claim waits for the player's own writes to settle (`externalSettleDelay`).
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    let player = showing.player
                    func settles(_ read: () -> Bool?, to expected: Bool?) async -> Bool {
                        guard let expected else { return true }
                        return await waitUntilEngine(timeout: 3) { read() == expected }
                    }
                    #expect(await settles({ player?.avPlayer.isMuted }, to: expect["muted"] as? Bool), "\(at) muted")
                    #expect(await settles({ player?.looping }, to: expect["loops"] as? Bool), "\(at) loops")
                    #expect(await settles({ showing.ownsSound }, to: expect["ownsSound"] as? Bool), "\(at) ownsSound")
                default:
                    Issue.record("unknown op \(op) in \(at)")
                }
            }
        }
    }
}

/// An item that can be told to have failed, as AVFoundation's does when its load fails: the pool's
/// "a borrow never inherits a failure" rule reads `status`.
private final class FailableItem: AVPlayerItem {
    var failed = false
    override var status: AVPlayerItem.Status { failed ? .failed : super.status }
}

/// A bare player parked at a fixed playhead, for the cases that check a kept playhead.
private final class FixedPlayheadPlayer: AVPlayer {
    private var ms: Int = 0
    convenience init(playerItem: AVPlayerItem?, ms: Int) {
        self.init(playerItem: playerItem)
        self.ms = ms
    }
    override func currentTime() -> CMTime { CMTime(value: CMTimeValue(ms), timescale: 1_000) }
}
