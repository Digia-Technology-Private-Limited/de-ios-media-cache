import AVFoundation
import Foundation
import Testing

@testable import DigiaVideoEngine

// How the viewer's window reaches the pool and the caches (T8): the driver keeps the players
// either side until the new page's first frame, neighbours wait paused and muted at their
// playhead, and the bytes two pages away are warmed through the host's warm. The rail's handover
// is tested in the core. Real `VideoPlayerPool`s on bare players; only the warm is
// recorded.

private final class WarmLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    var all: [String] { lock.withLock { calls } }
    func add(_ call: String) { lock.withLock { calls.append(call) } }
}

/// Holds every warm until the test finishes it, and records each start and each throughput vote, so
/// a test sees exactly which warms the driver started and which it counted. `immediate` answers each
/// warm at once with that many bytes instead.
private final class WarmProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [String] = []
    private var held: [CheckedContinuation<Int, Never>?] = []
    private var votes = 0
    private let immediate: Int?

    init(immediate: Int? = nil) { self.immediate = immediate }

    var started: [String] { lock.withLock { starts } }
    var voted: Int { lock.withLock { votes } }

    func warm(_ url: String) async -> Int {
        if let immediate {
            lock.withLock { starts.append(url); held.append(nil) }
            return immediate
        }
        return await withCheckedContinuation { continuation in
            lock.withLock { starts.append(url); held.append(continuation) }
        }
    }

    func vote() { lock.withLock { votes += 1 } }

    /// Answers the `n`th warm started (0-based), whether or not its task was cancelled meanwhile.
    func finish(start n: Int, delivered: Int = storyFirstBytes) {
        lock.withLock { () -> CheckedContinuation<Int, Never>? in
            defer { held[n] = nil }
            return held[n]
        }?.resume(returning: delivered)
    }

    func finishAll() { for n in 0..<started.count { finish(start: n, delivered: 0) } }
}

/// Counts the resets a player tells its observers, to show an observer is still registered.
@MainActor
private final class ResetWatcher: DigiaVideoPlayerObserver {
    var resets = 0
    func videoPlayer(_ player: DigiaVideoPlayer, didResetTo url: URL?) { resets += 1 }
}

extension EngineTests {
    @MainActor
    @Suite("Story plan driver", .tags(.inline, .media, .unit))
    struct StoryPlanDriverTests {
        /// Five video stories. The players play the Test Kit's movie from disk, so an item never fails
        /// (a failed item is replaced on its next borrow, which would hide a reload).
        private let stories: [String] = {
            let movie = EngineTestkit.workspaceURL()?.appendingPathComponent("testkit/mock-server/assets/movie.mp4")
            return (0..<5).map { _ in movie?.absoluteString ?? "" }
        }()
        private let remote = (0..<5).map { "https://plan.test/\($0).mp4" }

        private func pool(size: Int) -> VideoPlayerPool {
            VideoPlayerPool(maxPlayers: size, makeItem: { AVPlayerItem(url: $0) })
        }

        private func key(_ index: Int) -> String { "c-story-\(index)" }

        private func update(
            _ driver: StoryPlanDriver, at index: Int, firstFrameShown: Bool, slow: Bool = false,
            stories: [String]? = nil
        ) {
            let stories = stories ?? self.stories
            driver.update(
                actions: StoryDownloadPlan.plan(
                    stories: stories.map { _ in .init(isVideo: true) }, currentIndex: index,
                    firstFrameShown: firstFrameShown, slowNetwork: slow),
                urlOf: { stories[$0] },
                isVideoOf: { _ in true },
                keyOf: { key($0) },
                keepPlayersFor: [index - 1, index + 1]
            )
        }

        // Guards `if keep.contains(index)` in `StoryPlanDriver.updatePlayers`.
        @Test("until the new page's first frame the players either side stay, those further away go")
        func neighboursStayUntilTheFirstFrame() throws {
            let pool = pool(size: 4)
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            update(driver, at: 1, firstFrameShown: true)
            #expect(driver.heldIndices == [0, 1, 2])
            let left = try #require(driver.heldPlayer(for: 1))

            // Swiped on to 2; its first frame has not shown yet.
            update(driver, at: 2, firstFrameShown: false)

            #expect(driver.heldIndices == [1, 2], "page 1 (just left) stays, page 0 (two away) goes")
            #expect(pool.heldKeys == [key(1), key(2)])
            #expect(driver.heldPlayer(for: 1) === left)
            driver.cancelAll()
            #expect(pool.heldKeys.isEmpty)
        }

        // Guards `weak var player` in `StoryPlanDriver.Held`: a strong hold keeps an evicted player (and its
        // AVPlayer) alive until the next update.
        @Test("a player the pool destroys under memory pressure is freed at once, before the next update")
        func evictedPlayerIsFreedAtOnce() {
            let pool = pool(size: 4)
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            update(driver, at: 1, firstFrameShown: true)
            weak var current: DigiaVideoPlayer?
            weak var next: DigiaVideoPlayer?
            do {
                current = driver.heldPlayer(for: 1)
                next = driver.heldPlayer(for: 2)
            }
            #expect(next != nil)

            pool.onMemoryPressure()

            #expect(pool.heldKeys == [key(1)], "the page on screen stays, the neighbours are evicted")
            #expect(next == nil, "the destroyed neighbour is not kept by the driver")
            #expect(current != nil, "the borrowed page on screen stays alive")
            // The next update treats the destroyed hold as gone and borrows a fresh player.
            update(driver, at: 1, firstFrameShown: true)
            #expect(driver.heldIndices == [0, 1, 2])
            driver.cancelAll()
        }

        // Guards `prepareNeighbour` (pause and mute, no seek) for a kept and a ranked-down page.
        @Test("the page left waits paused and muted at its playhead, so swiping back resumes it (N9)")
        func pageLeftWaitsAtItsPlayhead() throws {
            let pool = pool(size: 4)
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            update(driver, at: 1, firstFrameShown: true)
            let left = try #require(driver.heldPlayer(for: 1))
            let item = left.avPlayer.currentItem
            left.avPlayer.isMuted = false
            left.avPlayer.play()

            update(driver, at: 2, firstFrameShown: false)
            #expect(left.avPlayer.rate == 0, "the page left does not play on behind the new one")
            #expect(left.avPlayer.isMuted)
            update(driver, at: 2, firstFrameShown: true)

            // Swiping back borrows page 1's key: the same player, with the same item.
            let back = pool.borrow(key: key(1), url: URL(string: stories[1])!, priority: .viewerPage)
            #expect(back === left)
            #expect(back.avPlayer.currentItem === item)
            #expect(pool.priority(of: key(1)) == .viewerPage)
            driver.cancelAll()
        }

        // Guards the `.firstBytes` arm of `StoryPlanDriver.updateBytes`.
        @Test("the first bytes two pages ahead and behind are warmed through the host's warm")
        func firstBytesAreWarmed() async {
            let log = WarmLog()
            let driver = StoryPlanDriver(pool: pool(size: 4), warm: { url, kind, bytes in
                log.add("\(url) \(kind) \(bytes.map(String.init) ?? "-")")
                return bytes ?? 0
            })
            update(driver, at: 2, firstFrameShown: true, stories: remote)
            _ = await waitUntilEngine(timeout: 2) { log.all.count >= 2 }

            #expect(Set(log.all) == [
                "https://plan.test/4.mp4 video \(storyFirstBytes)",
                "https://plan.test/0.mp4 video \(storyFirstBytes)",
            ])
            driver.cancelAll()
        }

        /// Answers after `seconds` whatever the task's state: a warm that does not notice a cancel.
        private static func laterNoMatterWhat(_ seconds: Double, _ value: Int) async -> Int {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { continuation.resume(returning: value) }
            }
        }

        /// A throughput seeded with one 512 KiB sample that took `seededElapsed` seconds (10 reads as
        /// slow, 0.5 as fast), fed by a driver whose warms answer `delivered` (nil: all that was asked)
        /// after 0.1 s. Every warm the driver reports is taken as lasting `reportedElapsed` seconds, so
        /// the verdict never depends on the real clock; `act` gets a log with one entry per report to
        /// wait on.
        private func verdict(
            seededElapsed: TimeInterval, reportedElapsed: TimeInterval = 0.5, delivered: Int?,
            then act: (StoryPlanDriver, WarmLog) async -> Void
        ) async -> SlowNetworkThroughput {
            let throughput = SlowNetworkThroughput()
            throughput.note(bytes: storyFirstBytes, elapsed: seededElapsed)
            let reports = WarmLog()
            let driver = StoryPlanDriver(
                pool: pool(size: 4),
                warm: { _, _, bytes in await Self.laterNoMatterWhat(0.1, delivered ?? bytes ?? 0) },
                onWarm: { bytes, _ in
                    throughput.note(bytes: bytes, elapsed: reportedElapsed)
                    reports.add("\(bytes)")
                })
            update(driver, at: 2, firstFrameShown: true, stories: remote)
            await act(driver, reports)
            driver.cancelAll()
            return throughput
        }

        private func isSlow(_ throughput: SlowNetworkThroughput) -> Bool {
            slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: throughput.lastKbps)
        }

        // Guards `guard !Task.isCancelled` ahead of `onWarm` in `StoryPlanDriver.updateBytes` (V8-01):
        // a warm the plan moved on from, though it ended with bytes in hand, measured nothing.
        @Test("a warm cancelled when the plan moves on leaves a slow verdict slow")
        func cancelledWarmDoesNotVote() async {
            let throughput = await verdict(seededElapsed: 10, delivered: nil) { driver, _ in
                try? await Task.sleep(nanoseconds: 30_000_000)
                driver.cancelAll()
                try? await Task.sleep(nanoseconds: 300_000_000)
            }

            #expect(isSlow(throughput), "the cancelled warm's sample would read as a fast link")
        }

        // Guards the 0-byte discard in `SlowNetworkThroughput.note`, which `updateBytes` feeds: a warm
        // that failed delivers 0 bytes and votes nothing (counted, it would read 0 kbps and flip a fast
        // verdict to slow), while one that completed does (the control: the vote is wired).
        @Test("a failed warm votes nothing, a completed one does")
        func onlyACompletedWarmVotes() async {
            let failed = await verdict(seededElapsed: 0.5, delivered: 0) { _, reports in
                _ = await waitUntilEngine(timeout: 5) { !reports.all.isEmpty }
            }
            #expect(!isSlow(failed), "a warm that delivered nothing left the verdict as it was")

            let completed = await verdict(seededElapsed: 0.5, reportedElapsed: 10, delivered: nil) { _, reports in
                _ = await waitUntilEngine(timeout: 5) { !reports.all.isEmpty }
            }
            #expect(isSlow(completed), "a completed 512 KiB warm taking 10 s is a slow link")
        }

        // Guards the `.wholeFile` arm of `StoryPlanDriver.updateBytes` and its `isVideoOf` split: an image
        // is warmed whole as an image, a video whole as a video, and neither is a throughput sample.
        @Test("a whole-file action warms an image as an image and a video as a video, with no vote")
        func wholeFilesAreWarmedByKind() async {
            let log = WarmLog()
            let votes = WarmLog()
            let driver = StoryPlanDriver(
                pool: pool(size: 4),
                warm: { url, kind, bytes in
                    log.add("\(url) \(kind) \(bytes.map(String.init) ?? "-")")
                    return 0
                },
                onWarm: { bytes, _ in votes.add("\(bytes)") })

            driver.update(
                actions: [.wholeFile(index: 1), .wholeFile(index: 2)],
                urlOf: { "https://plan.test/\($0)" }, isVideoOf: { $0 == 2 }, keyOf: { key($0) })
            _ = await waitUntilEngine(timeout: 2) { log.all.count >= 2 }

            #expect(Set(log.all) == ["https://plan.test/1 image -", "https://plan.test/2 video -"])
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(votes.all.isEmpty)
            driver.cancelAll()
        }

        // Guards the `pool.borrow(key: key, url: url, priority: .onScreen)` hold in `storyRailHandover`.
        // Without it the card's player goes back to the free list in the gap, and the next borrow
        // under another key takes it and loads another video into it.
        @Test("tapping a playing card hands its player to the viewer, never freed or reused in between")
        func handoverKeepsTheCardsPlayer() throws {
            let pool = pool(size: 1)
            let card = URL(string: remote[0])!
            let tile = pool.borrow(key: key(0), url: card, priority: .onScreen)
            let item = tile.avPlayer.currentItem

            let handover = storyRailHandover(url: card, playing: true, key: key(0), pool: pool)
            // The card lets go as the viewer covers it, and something else asks for a player
            // before the page borrows.
            pool.giveBack(key: key(0), player: tile, priority: .onScreen)
            _ = pool.borrow(key: key(1), url: URL(string: remote[1])!, priority: .viewerNext)
            let page = pool.borrow(key: key(0), url: card, priority: .viewerPage)
            handover?.release()

            #expect(handover != nil)
            #expect(page === tile, "the viewer's page plays the card's own player")
            #expect(page.avPlayer.currentItem === item, "with the same item: nothing reloads, no black frame")
        }

        // Guards the `playing` check in `storyRailHandover`.
        @Test("a tap on a card that is not playing opens the viewer with nothing handed over")
        func stillCardHandsNothingOver() throws {
            let pool = pool(size: 2)
            _ = pool.borrow(key: key(0), url: URL(string: remote[0])!, priority: .onScreen)

            #expect(storyRailHandover(url: URL(string: remote[0])!, playing: false, key: key(0), pool: pool) == nil)
            #expect(
                storyRailHandover(url: URL(string: remote[1])!, playing: true, key: key(1), pool: pool) == nil,
                "no player to hand over")
        }

        // MARK: Driver state (parity with Android StoryPlanDriverTest)

        private func apply(
            _ driver: StoryPlanDriver, _ actions: [StoryDownloadPlan.Action], keepPlayersFor: Set<Int> = []
        ) {
            driver.update(
                actions: actions, urlOf: { remote[$0] }, isVideoOf: { _ in true }, keyOf: { key($0) },
                keepPlayersFor: keepPlayersFor)
        }

        private func driver(_ probe: WarmProbe, pool: VideoPlayerPool? = nil) -> StoryPlanDriver {
            StoryPlanDriver(
                pool: pool ?? self.pool(size: 4), warm: { url, _, _ in await probe.warm(url) },
                onWarm: { _, _ in probe.vote() })
        }

        private func settle() async { try? await Task.sleep(nanoseconds: 150_000_000) }

        // DRV-01
        // Guards `tasks[index] == nil` in the launch guard of `updateBytes`: two updates with the same window,
        // the first warm not yet done, start one warm.
        @Test("a warm still in flight is not started again")
        func aWarmStillInFlightIsNotStartedAgain() async {
            let probe = WarmProbe()
            let driver = driver(probe)
            apply(driver, [.firstBytes(index: 2)])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 1 })

            apply(driver, [.firstBytes(index: 2)])
            await settle()

            #expect(probe.started == [remote[2]])
            driver.cancelAll()
            probe.finishAll()
        }

        // DRV-02
        // Guards `!warmed.contains(index)` in the launch guard and `warmed.formIntersection(wanted.keys)` in
        // `updateBytes`: a finished warm is not repeated while the window names it, and a return after
        // leaving the window warms again.
        @Test("a finished warm is not repeated until its index leaves the window and returns")
        func aFinishedWarmIsNotRepeatedUntilItsIndexLeavesTheWindowAndReturns() async {
            let probe = WarmProbe()
            let driver = driver(probe)
            apply(driver, [.firstBytes(index: 2)])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 1 })
            probe.finish(start: 0)
            #expect(await waitUntilEngine(timeout: 2) { probe.voted == 1 })

            apply(driver, [.firstBytes(index: 2)])
            await settle()
            #expect(probe.started == [remote[2]], "a finished warm is not repeated while still wanted")

            apply(driver, [.firstBytes(index: 3)])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 2 })
            probe.finish(start: 1)
            #expect(await waitUntilEngine(timeout: 2) { probe.voted == 2 })
            apply(driver, [.firstBytes(index: 2)])

            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 3 })
            #expect(probe.started == [remote[2], remote[3], remote[2]], "returning to the window warms again")
            driver.cancelAll()
            probe.finishAll()
        }

        // DRV-03
        // Guards the `delivered > 0` gate ahead of `warmed.insert(index)` in `updateBytes`: a warm that
        // delivered nothing is not marked done, so the same window tries it again; a warm that delivered
        // bytes still counts as done until its index leaves the window.
        @Test("a failed warm is retried in the same window, a completed one is not")
        func aFailedWarmIsRetriedInTheSameWindow() async {
            let failedProbe = WarmProbe(immediate: 0)
            let failedDriver = driver(failedProbe)
            apply(failedDriver, [.firstBytes(index: 2)])
            #expect(await waitUntilEngine(timeout: 2) { failedProbe.voted == 1 })
            await settle()

            apply(failedDriver, [.firstBytes(index: 2)])
            #expect(
                await waitUntilEngine(timeout: 2) { failedProbe.started.count == 2 },
                "zero bytes delivered, so the same window warms again")
            failedDriver.cancelAll()

            let completedProbe = WarmProbe(immediate: storyFirstBytes)
            let completedDriver = driver(completedProbe)
            apply(completedDriver, [.firstBytes(index: 2)])
            #expect(await waitUntilEngine(timeout: 2) { completedProbe.voted == 1 })
            await settle()

            apply(completedDriver, [.firstBytes(index: 2)])
            await settle()
            #expect(
                completedProbe.started == [remote[2]],
                "bytes were delivered, so the same window does not warm again")
            completedDriver.cancelAll()
        }

        // DRV-04
        // Guards `guard !Task.isCancelled` ahead of `tasks[index] = nil` and `warmed.insert(index)` in
        // `updateBytes`: the window leaves index 2 and returns, so a second warm is the tracked one; the first
        // warm, which does not notice its cancel and answers late, must not vote, forget or mark the
        // replacement, or the next window change could no longer cancel it.
        @Test("a cancelled warm completing late neither forgets nor marks the replacement warm")
        func aStaleWarmCompletionNeitherForgetsNorMarksTheReplacementWarm() async {
            let probe = WarmProbe()
            let driver = driver(probe)
            apply(driver, [.firstBytes(index: 2)])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 1 })
            apply(driver, [.firstBytes(index: 3)])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 2 })
            apply(driver, [.firstBytes(index: 2)])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 3 })
            #expect(probe.started == [remote[2], remote[3], remote[2]])

            probe.finish(start: 0)
            await settle()
            #expect(probe.voted == 0, "the cancelled warm voted nothing")
            apply(driver, [.firstBytes(index: 2)])
            await settle()
            #expect(probe.started.count == 3, "the replacement warm is not started a second time")

            apply(driver, [.firstBytes(index: 3)])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 4 })
            probe.finish(start: 2)
            await settle()
            #expect(probe.voted == 0, "the replacement was still tracked, so leaving the window cancelled it")
            driver.cancelAll()
            probe.finishAll()
        }

        // DRV-05
        // Guards `if want.priority != .viewerPage { prepareNeighbour(player) }` in `updatePlayers`: the current
        // page is held and left as it is (its own showing drives it); a neighbour is held and waits paused and
        // muted.
        @Test("the current page is held without being prepared; a neighbour is held, paused and muted")
        func theCurrentPageIsHeldWithoutPreparingAndANeighbourIsHeldAndPrepared() throws {
            let pool = pool(size: 4)
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            // Both players are playing and unmuted when the plan reaches them.
            for index in [1, 2] {
                let player = pool.borrow(key: key(index), url: URL(string: remote[index])!, priority: .onScreen)
                player.avPlayer.isMuted = false
                player.avPlayer.play()
            }

            apply(driver, [.player(index: 1, priority: .viewerPage), .player(index: 2, priority: .viewerNext)])

            let page = try #require(driver.heldPlayer(for: 1))
            let next = try #require(driver.heldPlayer(for: 2))
            #expect(driver.heldIndices == [1, 2])
            #expect(page.avPlayer.rate > 0 && !page.avPlayer.isMuted, "the current page is not prepared")
            #expect(next.avPlayer.rate == 0 && next.avPlayer.isMuted, "the neighbour waits paused and muted")
            driver.cancelAll()
        }

        // Guards `openAtRememberedStart` and its call after `pool.borrow` in `updatePlayers`: a neighbour the driver
        // takes for a reel that was left at 2 s opens there (the seek waits for the item), and with no `startOf`
        // answer (or none set) the player stays where the pool puts it.
        @Test("startOf opens a player the driver takes where the page was left; with no answer it stays at the start", .enabled(if: testkitAvailable, testkitSkipReason))
        func startOfOpensATakenPlayerWhereThePageWasLeft() async throws {
            let pool = pool(size: 4)
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            driver.startOf = { $0 == 2 ? 2_000 : nil }
            driver.update(
                actions: [.player(index: 1, priority: .viewerPage), .player(index: 2, priority: .viewerNext),
                          .player(index: 3, priority: .viewerNext)],
                urlOf: { stories[$0] }, isVideoOf: { _ in true }, keyOf: { key($0) })
            let remembered = try #require(driver.heldPlayer(for: 2))
            let fresh = try #require(driver.heldPlayer(for: 3))

            #expect(await waitUntilEngine { remembered.avPlayer.currentTime().seconds >= 1.9 }, "opened where it was left")
            #expect(fresh.avPlayer.currentTime().seconds < 0.5, "no answer: it stays at the start")
            driver.cancelAll()
        }

        // DRV-06
        // Guards the order in `updatePlayers`: `pool.borrow` of the new rank before `pool.giveBack` of the old.
        // Reversed, the player is freed in between and the free clears the observers of every holder, so a
        // watcher on a page that changes rank on a swipe would hear nothing from then on.
        @Test("a swipe takes the new rank's hold before giving the old one back")
        func aSwipeTakesTheNewRankBeforeGivingTheOldOneBack() throws {
            let pool = pool(size: 4)
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            apply(driver, [.player(index: 1, priority: .viewerPage), .player(index: 2, priority: .viewerNext)])
            let leaving = try #require(driver.heldPlayer(for: 1))
            let arriving = try #require(driver.heldPlayer(for: 2))
            let watchLeaving = ResetWatcher(), watchArriving = ResetWatcher()
            leaving.add(observer: watchLeaving)
            arriving.add(observer: watchArriving)

            apply(driver, [
                .player(index: 2, priority: .viewerPage), .player(index: 3, priority: .viewerNext),
                .player(index: 1, priority: .viewerPrev),
            ])

            #expect(driver.heldPlayer(for: 1) === leaving && driver.heldPlayer(for: 2) === arriving)
            #expect(pool.priority(of: key(2)) == .viewerPage)
            #expect(pool.priority(of: key(1)) == .viewerPrev)
            let probeItem = AVPlayerItem(url: URL(string: "https://plan.test/probe.mp4")!)
            leaving.replace(item: probeItem)
            arriving.replace(item: AVPlayerItem(url: URL(string: "https://plan.test/probe2.mp4")!))
            #expect(watchLeaving.resets == 1 && watchArriving.resets == 1, "both watchers are still registered")
            driver.cancelAll()
        }

        // Guards the `reRanksKeptHolds` branch of `updatePlayers`, and its direction: the page just left is
        // behind the new page after a swipe on, and ahead of it after a swipe back. Off, a kept hold keeps
        // the rank it had.
        @Test("a kept hold takes the rank its page has now: behind after a swipe on, ahead after a swipe back")
        func aKeptHoldTakesTheRankItsPageHasNow() {
            let pool = pool(size: 4)
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            let plain = StoryPlanDriver(pool: self.pool(size: 4), warm: { _, _, _ in 0 })
            driver.reRanksKeptHolds = true

            update(driver, at: 1, firstFrameShown: true)
            update(driver, at: 2, firstFrameShown: false)
            #expect(pool.priority(of: key(1)) == .viewerPrev, "page 1 was left to the next page")
            update(driver, at: 2, firstFrameShown: true)
            update(driver, at: 1, firstFrameShown: false)
            #expect(pool.priority(of: key(2)) == .viewerNext, "page 2 was left back to the previous page")
            #expect(pool.priority(of: key(1)) == .viewerPage)

            update(plain, at: 1, firstFrameShown: true)
            update(plain, at: 2, firstFrameShown: false)
            #expect(plain.heldIndices == [1, 2])
            driver.cancelAll(); plain.cancelAll()
        }

        // Guards `isKnownFailed` in `updatePlayers` and `updateBytes`: an opted-in plan neither holds nor
        // warms a link the pool remembers as failed, and gives back a hold it took before the link failed;
        // a plan that did not opt in does both as before.
        @Test("an opted-in plan neither holds nor warms a link that failed with a 4xx, and lets go of one it held")
        func anOptedInPlanSkipsAKnownFailure() async {
            let probe = WarmProbe(immediate: storyFirstBytes)
            let pool = pool(size: 4)
            let optedIn = driver(probe, pool: pool)
            optedIn.usesNegativeCache = true
            let window: [StoryDownloadPlan.Action] = [
                .player(index: 1, priority: .viewerPage), .player(index: 2, priority: .viewerNext),
                .firstBytes(index: 3), .player(index: 0, priority: .viewerPrev),
            ]
            pool.recordFailure(.player(.http(403)), for: URL(string: remote[3])!)
            pool.recordFailure(.player(.http(503)), for: URL(string: remote[0])!)
            apply(optedIn, window)
            #expect(optedIn.heldIndices == [0, 1, 2])

            pool.recordFailure(.player(.http(404)), for: URL(string: remote[2])!)
            apply(optedIn, window)
            await settle()

            #expect(optedIn.heldIndices == [0, 1], "page 2 is let go; page 0 failed with a 5xx, which is not remembered")
            #expect(pool.heldKeys == [key(0), key(1)])
            #expect(!probe.started.contains(remote[3]), "the 403 link is not warmed")

            let plainProbe = WarmProbe(immediate: storyFirstBytes)
            let plain = driver(plainProbe, pool: self.pool(size: 4))
            apply(plain, window)
            await settle()
            #expect(plain.heldIndices == [0, 1, 2])
            #expect(plainProbe.started == [remote[3]])
            optedIn.cancelAll(); plain.cancelAll()
        }

        // DRV-08
        // Guards the first loop of `updatePlayers` (`pool.heldPlayer(for: entry.key) !== entry.player`): a hold
        // the pool took back is forgotten, so the next update borrows the key anew instead of trusting a hold
        // that is gone.
        @Test("a key whose hold the pool took back is held again by the next update")
        func aKeyThatNowNamesAnotherPlayerMovesItsHold() throws {
            let pool = pool(size: 4)
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            apply(driver, [.player(index: 2, priority: .viewerPrev)])
            let old = try #require(driver.heldPlayer(for: 2))
            pool.onMemoryPressure()
            #expect(pool.heldPlayer(for: key(2)) == nil, "memory pressure took the previous page's hold back")

            apply(driver, [.player(index: 2, priority: .viewerPrev)])

            let renewed = try #require(driver.heldPlayer(for: 2))
            #expect(renewed !== old)
            #expect(pool.heldPlayer(for: key(2)) === renewed, "the driver's hold is the pool's current one")
            #expect(pool.heldKeys == [key(2)])
            driver.cancelAll()
            #expect(pool.heldKeys.isEmpty)
        }

        // DRV-10
        // Guards the three steps of `cancelAll`: the give-back loop (every hold goes back), `tasks` cancel (a warm
        // in flight votes nothing) and `warmed.removeAll()` (a finished warm is forgotten, so the same window
        // warms again).
        @Test("cancelAll gives back every hold, cancels warms and forgets what was warmed")
        func cancelAllGivesBackEveryHoldCancelsWarmsAndForgetsWhatWasWarmed() async {
            let probe = WarmProbe()
            let pool = pool(size: 4)
            let driver = driver(probe, pool: pool)
            apply(driver, [
                .player(index: 1, priority: .viewerPage), .player(index: 2, priority: .viewerNext),
                .firstBytes(index: 3), .firstBytes(index: 4),
            ])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 2 })
            let three = probe.started.firstIndex(of: remote[3]) ?? 0
            let four = probe.started.firstIndex(of: remote[4]) ?? 1
            probe.finish(start: three)
            #expect(await waitUntilEngine(timeout: 2) { probe.voted == 1 })
            #expect(pool.heldKeys == [key(1), key(2)])

            driver.cancelAll()
            #expect(pool.heldKeys.isEmpty, "every hold went back")
            #expect(driver.heldIndices.isEmpty)
            probe.finish(start: four)
            await settle()
            #expect(probe.voted == 1, "the warm in flight was cancelled, so its late answer voted nothing")

            apply(driver, [.player(index: 1, priority: .viewerPage), .firstBytes(index: 3), .firstBytes(index: 4)])
            #expect(await waitUntilEngine(timeout: 2) { probe.started.count == 4 })
            #expect(probe.started.filter { $0 == remote[3] }.count == 2, "the finished warm is forgotten too")
            #expect(probe.started.filter { $0 == remote[4] }.count == 2)
            #expect(pool.heldKeys == [key(1)], "the holds are taken again")
            driver.cancelAll()
            probe.finishAll()
        }
    }
}
