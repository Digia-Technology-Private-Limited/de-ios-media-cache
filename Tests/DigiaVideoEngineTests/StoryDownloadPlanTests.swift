import Foundation
import Testing

@testable import DigiaVideoEngine

/// The plan's rules: the window shapes, the cold start, the slow network, images, and the two guards
/// no surface can reach (`StoryViewer` never passes `rangeSupported: false`, and it clamps its index
/// and returns on no stories before it plans). The core keeps one test that the viewer carries the
/// plan out (`StoryPageTests`).
extension EngineTests {
    @Suite("StoryDownloadPlan", .tags(.media, .unit))
    struct StoryDownloadPlanTests {
        private let video = StoryDownloadPlan.Item(isVideo: true)

        private func player(_ index: Int, _ priority: PoolPriority) -> StoryDownloadPlan.Action {
            .player(index: index, priority: priority)
        }

        private func wholeFile(_ index: Int) -> StoryDownloadPlan.Action {
            .wholeFile(index: index)
        }

        /// One window: the stories, where the viewer is, and the plan it must make.
        struct Shape: CustomTestStringConvertible, Sendable {
            let name: String
            let isVideo: [Bool]
            let current: Int
            var firstFrameShown = true
            var slow = false
            let plan: [StoryDownloadPlan.Action]
            var testDescription: String { name }
        }

        static let shapes: [Shape] = [
            Shape(
                name: "open at the first story: its player, the next one's, the first bytes two ahead",
                isVideo: [true, true, true, true], current: 0,
                plan: [.player(index: 0, priority: .viewerPage), .player(index: 1, priority: .viewerNext), .firstBytes(index: 2)]),
            Shape(
                name: "open in the middle: players either side, first bytes two either side",
                isVideo: Array(repeating: true, count: 5), current: 2,
                plan: [
                    .player(index: 2, priority: .viewerPage), .player(index: 3, priority: .viewerNext), .firstBytes(index: 4),
                    .player(index: 1, priority: .viewerPrev), .firstBytes(index: 0),
                ]),
            Shape(
                name: "open on the second story: the first one behind it, no bytes before it",
                isVideo: Array(repeating: true, count: 5), current: 1,
                plan: [
                    .player(index: 1, priority: .viewerPage), .player(index: 2, priority: .viewerNext), .firstBytes(index: 3),
                    .player(index: 0, priority: .viewerPrev),
                ]),
            Shape(
                name: "open on the last story: only backward",
                isVideo: Array(repeating: true, count: 5), current: 4,
                plan: [.player(index: 4, priority: .viewerPage), .player(index: 3, priority: .viewerPrev), .firstBytes(index: 2)]),
            Shape(
                name: "a slow network: the current player and the next story's first bytes only",
                isVideo: Array(repeating: true, count: 5), current: 2, slow: true,
                plan: [.player(index: 2, priority: .viewerPage), .firstBytes(index: 3)]),
            Shape(
                name: "before the first frame: the story's own player alone",
                isVideo: Array(repeating: true, count: 4), current: 0, firstFrameShown: false,
                plan: [.player(index: 0, priority: .viewerPage)]),
            Shape(
                name: "an image is warmed whole and never takes a player; the video after it gets first bytes",
                isVideo: [true, false, true], current: 0,
                plan: [.player(index: 0, priority: .viewerPage), .wholeFile(index: 1), .firstBytes(index: 2)]),
        ]

        // Fails if a window action moves: the forward `firstBytes(n+2)`, the last story's backward
        // `firstBytes(n-2)`, the general branch's `player(n-1)`, the `!firstFrameShown` return, the early
        // `slowNetwork` return, and `playerOrWholeFile` for an image.
        @Test("the plan holds players and warms bytes by the window rules", arguments: StoryDownloadPlanTests.shapes)
        func windowShapes(_ shape: Shape) {
            #expect(StoryDownloadPlan.plan(
                stories: shape.isVideo.map { .init(isVideo: $0) }, currentIndex: shape.current,
                firstFrameShown: shape.firstFrameShown, slowNetwork: shape.slow
            ) == shape.plan)
        }

        // Fails if no-Range byte actions stay FirstBytes: without Range only n±1
        // warm, as whole files, and the n±2 byte actions are dropped — the
        // `!rangeSupported` branch. CA-14, NW-09: on a slow or metered network
        // nothing but the page on screen is downloaded from such an origin, not
        // even the next page's whole file — the `slowNetwork || meteredNetwork` return.
        @Test("no-range server warms whole files only for neighbours, and none on a slow or metered network")
        func noRangeServerWarmsWholeFilesOnlyForNeighbours() {
            let stories = [video, video, video, video, video]

            #expect(StoryDownloadPlan.plan(
                stories: stories, currentIndex: 2, firstFrameShown: true,
                slowNetwork: false, rangeSupported: false
            ) == [
                player(2, .viewerPage),
                player(3, .viewerNext),
                player(1, .viewerPrev),
            ])
            #expect(StoryDownloadPlan.plan(
                stories: stories, currentIndex: 2, firstFrameShown: true,
                slowNetwork: true, rangeSupported: false
            ) == [player(2, .viewerPage)])
            #expect(StoryDownloadPlan.plan(
                stories: stories, currentIndex: 2, firstFrameShown: true,
                slowNetwork: false, rangeSupported: false, meteredNetwork: true
            ) == [player(2, .viewerPage)])
            #expect(StoryDownloadPlan.plan(
                stories: stories, currentIndex: 2, firstFrameShown: true,
                slowNetwork: false, rangeSupported: true, meteredNetwork: true
            ).count == 5, "metered alone changes nothing for an origin with Range")
        }

        // Fails if a current page that gave up (its showing failed, or its link has a recorded failure) keeps its
        // neighbours waiting for a first frame it will never draw: the `!firstFrameShown && !currentGaveUp` gate
        // in plan. n±1 held and n±2 warmed, with the other window rules unchanged.
        @Test("with the opt-in, a current page that gave up still gets n±1 held and n±2 warmed")
        func aCurrentPageThatGaveUpStillGetsItsNeighboursHeldAndWarmed() {
            let stories = Array(repeating: video, count: 5)

            #expect(StoryDownloadPlan.plan(
                stories: stories, currentIndex: 2, firstFrameShown: false, slowNetwork: false, currentGaveUp: true
            ) == [
                player(2, .viewerPage),
                player(3, .viewerNext), .firstBytes(index: 4),
                player(1, .viewerPrev), .firstBytes(index: 0),
            ])
            // As after a first frame: a slow network still plans only the next story's first bytes.
            #expect(StoryDownloadPlan.plan(
                stories: stories, currentIndex: 2, firstFrameShown: false, slowNetwork: true, currentGaveUp: true
            ) == [player(2, .viewerPage), .firstBytes(index: 3)])
        }

        // Fails if a caller that does not opt in stops waiting: the plan without `currentGaveUp` must still plan
        // only the current page before a first frame, and `currentGaveUp: false` must be that same plan.
        @Test("without the opt-in the plan still waits for the first frame")
        func withoutTheOptInThePlanStillWaitsForTheFirstFrame() {
            let stories = Array(repeating: video, count: 5)
            let waiting = [player(2, .viewerPage)]

            #expect(StoryDownloadPlan.plan(
                stories: stories, currentIndex: 2, firstFrameShown: false, slowNetwork: false
            ) == waiting)
            #expect(StoryDownloadPlan.plan(
                stories: stories, currentIndex: 2, firstFrameShown: false, slowNetwork: false, currentGaveUp: false
            ) == waiting)
        }

        // Fails if an empty list or a bad index throws: the
        // `isEmpty || !indices.contains` guard.
        @Test("empty stories and out-of-range index plan nothing")
        func emptyStoriesAndOutOfRangeIndexPlanNothing() {
            #expect(StoryDownloadPlan.plan(
                stories: [], currentIndex: 0, firstFrameShown: true, slowNetwork: false
            ) == [])
            #expect(StoryDownloadPlan.plan(
                stories: [video], currentIndex: 9, firstFrameShown: true, slowNetwork: false
            ) == [])
        }
    }
}
