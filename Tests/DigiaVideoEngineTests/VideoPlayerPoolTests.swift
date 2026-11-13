import AVFoundation
import Foundation
import Testing

@testable import DigiaVideoEngine

// The pool's rules on bare players (no playback needed). The rules that need a mounted surface
// (`MediaVideo`, `MediaVideoPlayback`) are tested in the core.

extension EngineTests {
    @MainActor
    @Suite("VideoPlayerPool", .tags(.media, .unit))
    struct VideoPlayerPoolTests {
        private func pool(
            size: Int, ceiling: Int? = nil, time: FakeTime = FakeTime(), onRefused: @escaping @MainActor () -> Void = {}
        ) -> VideoPlayerPool {
            VideoPlayerPool(
                maxPlayers: size, ceiling: ceiling, onCeilingRefused: onRefused,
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

        // Guards `livePlayerCeiling` (OD-24): the four decoder sessions iOS is assumed to have, minus one
        // for the host app's own video, and never below the pool size.
        @Test("the live-player ceiling is three, or the pool size when that is larger")
        func ceilingFormula() {
            #expect(livePlayerCeiling(poolSize: 2) == 3)
            #expect(livePlayerCeiling(poolSize: 3) == 3)
            #expect(livePlayerCeiling(poolSize: 4) == 4)
            #expect(livePlayerCeiling(poolSize: 1, decoderSessions: 2) == 1)
        }

        // Guards the `holders.count >= ceiling` gate in `borrow`: below it every borrow of either stage
        // is served (an extra above the pool size) and nobody is taken back.
        @Test("below the ceiling everyone gets a player and nobody is evicted")
        func belowTheCeilingEveryoneIsServed() {
            let pool = pool(size: 1, ceiling: 4)
            var evicted = 0
            for (key, priority) in [("a", PoolPriority.onScreen), ("b", .onScreen), ("c", .viewerNext), ("d", .viewerPage)] {
                #expect(pool.borrow(key: key, url: url(key), priority: priority) != nil, "\(key)")
                _ = pool.observeEviction(of: key) { evicted += 1 }
            }

            #expect(pool.livePlayerCount == 4)
            #expect(evicted == 0)
        }

        // Guards the Stage-2 branch at the ceiling in `borrow`: refused (its still), and reported.
        @Test("a Stage-2 borrow at the ceiling is refused and reported")
        func stageTwoRefusedAtTheCeiling() {
            var refused = 0
            let pool = pool(size: 1, ceiling: 2, onRefused: { refused += 1 })
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            _ = pool.borrow(key: "b", url: url("b"), priority: .viewerPage)

            #expect(pool.borrow(key: "c", url: url("c"), priority: .onScreen) == nil)

            #expect(refused == 1)
            #expect(pool.heldKeys == ["a", "b"])
            #expect(pool.livePlayerCount == 2)
        }

        // Guards `.min(by: seq)` over the holders with no Stage-1 hold in `borrow`, and `evict`'s observer
        // call: Stage 1 takes the least recently borrowed Stage-2 holder, and that holder is told.
        @Test("Stage 1 at the ceiling takes the least recently borrowed Stage-2 holder")
        func stageOneTakesTheLeastRecentStageTwoHolder() throws {
            let pool = pool(size: 1, ceiling: 2)
            let first = try #require(pool.borrow(key: "a", url: url("a"), priority: .onScreen))
            _ = pool.borrow(key: "b", url: url("b"), priority: .onScreen)
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen) // a is the most recent now
            var evicted: [String] = []
            for key in ["a", "b"] { _ = pool.observeEviction(of: key) { evicted.append(key) } }

            #expect(pool.borrow(key: "page", url: url("p"), priority: .viewerPage) != nil)

            #expect(evicted == ["b"])
            #expect(pool.heldKeys == ["a", "page"])
            #expect(pool.heldPlayer(for: "a") === first)
            #expect(pool.livePlayerCount == 2)
        }

        // Guards `holds.allSatisfy { !$0.isStage1 }` in `borrow` and the missing refusal for Stage 1: with
        // only Stage-1 holders at the ceiling, a Stage-1 borrow goes one over and takes nobody's player.
        @Test("Stage 1 never takes a Stage-1 holder's player and is never refused")
        func stageOneIsNeverRefusedAndNeverTakesStageOne() {
            let pool = pool(size: 1, ceiling: 2)
            _ = pool.borrow(key: "page", url: url("p"), priority: .viewerPage)
            _ = pool.borrow(key: "next", url: url("n"), priority: .viewerNext)
            var evicted = 0
            for key in ["page", "next"] { _ = pool.observeEviction(of: key) { evicted += 1 } }

            #expect(pool.borrow(key: "prev", url: url("v"), priority: .viewerPrev) != nil)

            #expect(evicted == 0)
            #expect(pool.livePlayerCount == 3, "one over the ceiling")
        }

        // Guards the per-hold check in `borrow` (R1-10, OD-24): a rail card borrowing the viewer page's key
        // adds a Stage-2 hold but never makes the key a Stage-2 holder, even when it is the oldest.
        @Test("a rail borrow of the viewer's key never makes it evictable")
        func railBorrowOfTheViewersKeyDoesNotMakeItEvictable() {
            let pool = pool(size: 1, ceiling: 2)
            _ = pool.borrow(key: "story-1", url: url("a"), priority: .viewerPage)
            _ = pool.borrow(key: "story-1", url: url("a"), priority: .onScreen)
            _ = pool.borrow(key: "other", url: url("b"), priority: .onScreen)
            var evicted: [String] = []
            for key in ["story-1", "other"] { _ = pool.observeEviction(of: key) { evicted.append(key) } }

            _ = pool.borrow(key: "next", url: url("c"), priority: .viewerNext)

            #expect(evicted == ["other"])
            #expect(pool.heldKeys == ["story-1", "next"])
        }

        // Guards `holds.remove(at:)` in `giveBack` (OD-10, R2-06a): once the viewer lets its page go, the key
        // is a Stage-2 holder again and the next Stage-1 borrow can take it.
        @Test("a key drops to Stage 2 when the viewer gives it back")
        func keyDropsToStageTwoWhenTheViewerLetsGo() throws {
            let pool = pool(size: 1, ceiling: 2)
            let story = try #require(pool.borrow(key: "story-1", url: url("a"), priority: .viewerPage))
            _ = pool.borrow(key: "story-1", url: url("a"), priority: .onScreen)
            _ = pool.borrow(key: "other", url: url("b"), priority: .viewerNext)
            var evicted: [String] = []
            _ = pool.observeEviction(of: "story-1") { evicted.append("story-1") }

            pool.giveBack(key: "story-1", player: story, priority: .viewerPage)
            #expect(pool.priority(of: "story-1") == .onScreen)
            _ = pool.borrow(key: "page", url: url("c"), priority: .viewerPage)

            #expect(evicted == ["story-1"])
            #expect(pool.livePlayerCount == 2)
        }

        // Guards `player.pause()` in `giveBack`.
        @Test("giving a player back pauses it")
        func giveBackPauses() throws {
            let pool = pool(size: 2)
            let player = try #require(pool.borrow(key: "k", url: url("a"), priority: .onScreen))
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
            let player = try #require(pool.borrow(key: "a", url: url("a"), priority: .onScreen))
            let first = ResetCounter()
            player.add(observer: first)
            pool.giveBack(key: "a", player: player, priority: .onScreen)

            let next = try #require(pool.borrow(key: "b", url: url("b"), priority: .onScreen))

            #expect(next === player, "the free player is reused for the next key")
            #expect(first.resets == 0)
        }

        // Guards `owner` surviving `removeAllObservers()` in `giveBack`, and its clearing in `release()`
        // (R2-01): a drawer that lives as long as its player is told about a re-point made while nobody
        // holds it.
        @Test("the owner gets the reset of a re-point made after the last give-back, until release")
        func ownerOutlivesGiveBack() throws {
            let pool = pool(size: 1)
            let player = try #require(pool.borrow(key: "a", url: url("a"), priority: .onScreen))
            let owner = ResetCounter()
            player.owner = owner
            pool.giveBack(key: "a", player: player, priority: .onScreen)

            let next = try #require(pool.borrow(key: "b", url: url("b"), priority: .onScreen))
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
            let pool = pool(size: 1, ceiling: 4, time: time)
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let extra1 = try #require(pool.borrow(key: "b", url: url("b"), priority: .onScreen))
            let extra2 = try #require(pool.borrow(key: "c", url: url("c"), priority: .onScreen))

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
            let pool = pool(size: 1, ceiling: 4, time: time)
            _ = pool.borrow(key: "a", url: url("a"), priority: .onScreen)
            let extra = try #require(pool.borrow(key: "b", url: url("b"), priority: .onScreen))
            pool.giveBack(key: "b", player: extra, priority: .onScreen)
            time.advance(to: 3)

            let reused = try #require(pool.borrow(key: "c", url: url("c"), priority: .onScreen))
            time.advance(to: 20)

            #expect(reused === extra)
            #expect(pool.livePlayerCount == 2)
            #expect(reused.avPlayer.currentItem != nil)
        }

        // Guards `onMemoryPressure` (OD-24): idle players (free and parked) are destroyed, and so are the
        // players held only as the story's previous page, whose holders are told; everything else stays.
        @Test("memory pressure destroys idle players and the previous-page hold, and nothing else")
        func memoryPressureReleasesIdlePlayers() throws {
            let pool = pool(size: 2, ceiling: 6)
            _ = pool.borrow(key: "page", url: url("p"), priority: .viewerPage)
            _ = pool.borrow(key: "next", url: url("n"), priority: .viewerNext)
            let prev = try #require(pool.borrow(key: "prev", url: url("v"), priority: .viewerPrev))
            _ = pool.borrow(key: "shared", url: url("s"), priority: .viewerPrev)
            _ = pool.borrow(key: "shared", url: url("s"), priority: .onScreen)
            let idleA = try #require(pool.borrow(key: "idle-a", url: url("x"), priority: .onScreen))
            let idleB = try #require(pool.borrow(key: "idle-b", url: url("y"), priority: .onScreen))
            pool.giveBack(key: "idle-a", player: idleA, priority: .onScreen)
            pool.giveBack(key: "idle-b", player: idleB, priority: .onScreen)
            var told: [String] = []
            for key in ["prev", "shared", "next"] { _ = pool.observeEviction(of: key) { told.append(key) } }

            pool.onMemoryPressure()

            #expect(pool.heldKeys == ["page", "next", "shared"])
            #expect(told == ["prev"])
            #expect(prev.avPlayer.currentItem == nil)
            #expect(idleA.avPlayer.currentItem == nil && idleB.avPlayer.currentItem == nil)
            #expect(pool.livePlayerCount == 3)
        }

        /// A bare player parked at a fixed playhead, so the pool keeps it when it takes the player.
        private final class PlayheadPlayer: AVPlayer {
            override func currentTime() -> CMTime { CMTime(seconds: 5, preferredTimescale: 600) }
        }

        private func playheadPool(size: Int, ceiling: Int) -> VideoPlayerPool {
            VideoPlayerPool(
                maxPlayers: size, ceiling: ceiling, clock: { 0 }, schedule: { _, _ in }, post: { _ in },
                makeItem: { AVPlayerItem(url: $0) }, makePlayer: { DigiaVideoPlayer(player: PlayheadPlayer(playerItem: $0)) })
        }

        // Guards `waits` in `borrow` (R3-01, OD-22): a story page whose previous-page hold memory
        // pressure took starts from its own start when the user swipes back, not the kept playhead.
        @Test("a previous page taken by memory pressure does not resume when it is borrowed again")
        func keptPlayheadOnlyForAWaiter() throws {
            let pool = playheadPool(size: 2, ceiling: 3)
            _ = try #require(pool.borrow(key: "prev", url: url("v"), priority: .viewerPrev))
            pool.onMemoryPressure()

            let back = try #require(pool.borrow(key: "prev", url: url("v"), priority: .viewerPage))

            #expect(pool.takeResumeMs(for: "prev", player: back) == nil)
        }

        // Guards the `ceiling` limit on `evictedResume` in `take(_:of:)` (R3-04, N8): kept playheads of
        // keys that never wait or borrow again do not build up over a session.
        @Test("kept playheads of keys that never wait are capped at the ceiling")
        func keptPlayheadsAreCapped() throws {
            let pool = playheadPool(size: 2, ceiling: 3)
            for round in 0..<2 {
                for index in 0..<3 {
                    _ = try #require(pool.borrow(key: "card-\(round)-\(index)", url: url("c\(round)\(index)"), priority: .onScreen))
                }
                // Stage 1 takes all three, then lets go.
                let pages = try (0..<3).map { index in
                    ("page-\(round)-\(index)", try #require(pool.borrow(key: "page-\(round)-\(index)", url: url("p\(round)\(index)"), priority: .viewerPage)))
                }
                for (key, player) in pages { pool.giveBack(key: key, player: player, priority: .viewerPage) }
            }

            #expect(pool.keptPlayheadCount == 3)
        }

        // Guards `evict(key:)` in `onMemoryPressure` keeping no playhead (R4-02): a story page always
        // restarts, so a kept entry for the previous page would only push the oldest taken video's
        // playhead out of the capped map.
        @Test("memory pressure on the previous page keeps the taken videos' playheads")
        func memoryPressureKeepsTakenPlayheads() throws {
            let pool = playheadPool(size: 3, ceiling: 3)
            for key in ["a", "b", "c"] {
                _ = try #require(pool.borrow(key: key, url: url(key), priority: .onScreen))
            }
            // The story viewer takes all three; each canvas video waits.
            let pages: [(String, PoolPriority)] = [("prev", .viewerPrev), ("page", .viewerPage), ("next", .viewerNext)]
            let held = try pages.map { key, rank in (key, rank, try #require(pool.borrow(key: key, url: url(key), priority: rank))) }
            for key in ["a", "b", "c"] {
                _ = pool.wait(key: key, url: url(key), priority: .onScreen, wantsPlay: true, onAvailable: {})
            }

            pool.onMemoryPressure()
            for (key, rank, player) in held.dropFirst() { pool.giveBack(key: key, player: player, priority: rank) }
            let back = try #require(pool.borrow(key: "a", url: url("a"), priority: .onScreen))

            #expect(pool.takeResumeMs(for: "a", player: back) == 5_000)
        }

        // Guards `notifyEvicted(key)` after a re-point in `borrow` (OD-10, R2-06c).
        @Test("a borrow of a held key with another URL tells the other holders")
        func repointTellsTheOtherHolders() throws {
            let pool = pool(size: 2)
            let player = try #require(pool.borrow(key: "canvas", url: url("light"), priority: .onScreen))
            var told = 0
            _ = pool.observeEviction(of: "canvas") { told += 1 }

            let repointed = try #require(pool.borrow(key: "canvas", url: url("dark"), priority: .onScreen))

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
                guard let player = pool.borrow(key: key, url: url("v\(index % 7)"), priority: .onScreen) else { continue }
                let observer = pool.observeEviction(of: key) {}
                pool.removeEvictionObserver(observer, for: key)
                pool.giveBack(key: key, player: player, priority: .onScreen)
            }

            #expect(pool.bookkeepingCount <= pool.maxPlayers)
        }
    }
}

// MARK: - Shared pool cases

/// The Test Kit's pool decision table (`testkit/contracts/video-pool-cases.json`), run against the real
/// pool with bare players, a turn queue run by hand, and every core's same expectations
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

        @Test("every Test Kit pool case passes", arguments: VideoPoolCases.ids)
        func poolCase(_ id: String) throws {
            let defaults = try #require(VideoPoolCases.file?["defaults"] as? [String: Any])
            let entry = try #require(VideoPoolCases.cases.first { $0["id"] as? String == id })
            let poolConfig = (entry["pool"] ?? defaults["pool"]) as? [String: Int] ?? [:]
            var playerIds: [ObjectIdentifier: String] = [:]
            var pending: [@MainActor () -> Void] = []
            var reports = 0
            var evicted: [String] = []
            var woken: [String] = []
            var observed: Set<String> = []
            var tokens: [String: UUID] = [:]
            let pool = VideoPlayerPool(
                maxPlayers: poolConfig["size"] ?? 3, ceiling: poolConfig["ceiling"] ?? 3, onCeilingRefused: { reports += 1 },
                clock: { 0 }, schedule: { _, _ in }, post: { pending.append($0) },
                makeItem: { AVPlayerItem(url: $0) },
                makePlayer: { item in
                    let player = AVPlayer(playerItem: item)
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
                    // `wantsPlay` on a borrow only orders a queue, and iOS queues through `wait`.
                    let player = pool.borrow(key: key, url: url, priority: rank)
                    if let result = expect["result"] as? String {
                        #expect((player == nil ? "refused" : "granted") == result, "\(at)")
                    }
                    if let id = expect["player"] as? String {
                        #expect(player.flatMap { playerIds[ObjectIdentifier($0.avPlayer)] } == id, "\(at)")
                    }
                case "giveBack":
                    let player = try #require(pool.heldPlayer(for: key), "\(at)")
                    pool.giveBack(key: key, player: player, priority: rank)
                case "setWantsPlay":
                    // Nobody gives way inside Stage 2 (decision 2): a holder's wish changes nothing in
                    // the pool, so iOS keeps no holder flag. The case's later steps check exactly that.
                    _ = try #require(pool.heldPlayer(for: key), "\(at)")
                case "wait":
                    tokens[key] = pool.wait(key: key, url: url, priority: rank, wantsPlay: wantsPlay) { woken.append(key) }
                case "updateWait":
                    pool.updateWait(try #require(tokens[key], "\(at)"), wantsPlay: wantsPlay)
                case "cancelWait":
                    pool.cancelWait(try #require(tokens[key], "\(at)"))
                case "memoryPressure":
                    pool.onMemoryPressure()
                case "turn":
                    woken = []
                    let tasks = pending
                    pending = []
                    tasks.forEach { $0() }
                    if let expected = expect["woken"] as? [String] { #expect(woken == expected, "\(at)") }
                case "check":
                    if let held = expect["held"] as? Int { #expect(pool.heldKeys.count == held, "\(at) held") }
                    if let live = expect["live"] as? Int { #expect(pool.livePlayerCount == live, "\(at) live") }
                    if let queue = expect["queue"] as? [String] { #expect(pool.queuedKeys == queue, "\(at) queue") }
                    if let count = expect["ceilingReports"] as? Int { #expect(reports == count, "\(at) reports") }
                default:
                    Issue.record("unknown op \(op) in \(at)")
                }
                if let expected = expect["evicted"] as? [String], op != "check" {
                    #expect(evicted.sorted() == expected.sorted(), "\(at) evicted")
                }
            }
        }
    }
}
