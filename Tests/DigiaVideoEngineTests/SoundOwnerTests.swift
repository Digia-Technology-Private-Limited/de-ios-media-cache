import AVFoundation
import Foundation
import Testing

@testable import DigiaVideoEngine

// One Digia video makes sound at a time (VideoPlayerPool.sound, SoundSession). The owner's rules and
// the session's transitions run on fakes; the showing's part (when it claims, what it does when the
// sound is taken or refused) runs on a real pool with the Test Kit's movie, at volume 0.01.

@MainActor
private final class FakeClaimant: SoundClaimant {
    private(set) var taken = 0
    /// Who owned the sound when this claimant was told it lost it.
    private(set) var ownerWhenTold: SoundClaimant?
    /// Who it was told took the sound.
    private(set) var takenBy: SoundClaimant?
    private let sound: SoundOwner

    init(_ sound: SoundOwner) { self.sound = sound }

    func soundTaken(by newOwner: SoundClaimant) {
        taken += 1
        takenBy = newOwner
        ownerWhenTold = sound.currentOwner
    }
}

extension EngineTests {
    @MainActor
    @Suite("Sound owner", .tags(.media, .unit))
    struct SoundOwnerTests {
        // Fails if: `claim` stops granting an unowned sound, or `onOwnerChanged?(true)` is dropped from it.
        @Test("the first claim gets the sound and the hook hears nobody-to-somebody")
        func firstClaimIsGranted() {
            let sound = SoundOwner()
            var changes: [Bool] = []
            sound.onOwnerChanged = { changes.append($0) }
            let a = FakeClaimant(sound)

            #expect(sound.claim(a, reason: .authored))

            #expect(sound.hasOwner)
            #expect(sound.currentOwner === a)
            #expect(changes == [true])
        }

        // Fails if: `previous.soundTaken(by:)` is not called, is called before `owner = claimant`, is not
        // given the claimant, or the hook fires on a hand-over (changes would be [true, false, true]).
        @Test("an authored claim takes the sound from an authored owner, which is told after the new owner is set")
        func authoredTakesFromAuthored() {
            let sound = SoundOwner()
            var changes: [Bool] = []
            sound.onOwnerChanged = { changes.append($0) }
            let a = FakeClaimant(sound), b = FakeClaimant(sound)
            sound.claim(a, reason: .authored)

            #expect(sound.claim(b, reason: .authored))

            #expect(sound.currentOwner === b)
            #expect(a.taken == 1)
            #expect(a.ownerWhenTold === b, "the new owner is already set when the old one is told")
            #expect(a.takenBy === b, "and it is told who took the sound")
            #expect(b.taken == 0)
            #expect(changes == [true], "a hand-over is not a transition")
        }

        // Fails if: the refusal clause `self.reason == .user, reason == .authored` is dropped from `claim`.
        @Test("an authored claim is refused while a user's choice owns the sound")
        func authoredRefusedByUser() {
            let sound = SoundOwner()
            let owner = FakeClaimant(sound), other = FakeClaimant(sound)
            sound.claim(owner, reason: .user)

            #expect(!sound.claim(other, reason: .authored))

            #expect(sound.currentOwner === owner)
            #expect(owner.taken == 0)
        }

        // Fails if: a `.user` claim is refused or ignored when a user's choice owns the sound.
        @Test("a user claim takes the sound from another user's")
        func userTakesFromUser() {
            let sound = SoundOwner()
            let a = FakeClaimant(sound), b = FakeClaimant(sound)
            sound.claim(a, reason: .user)

            #expect(sound.claim(b, reason: .user))

            #expect(sound.currentOwner === b)
            #expect(a.taken == 1)
        }

        // Fails if: `release` clears the owner (or fires the hook) for a claimant that is not the owner.
        @Test("a release by anyone but the owner changes nothing; the owner's release ends the ownership")
        func releaseOnlyByTheOwner() {
            let sound = SoundOwner()
            var changes: [Bool] = []
            sound.onOwnerChanged = { changes.append($0) }
            let owner = FakeClaimant(sound), other = FakeClaimant(sound)
            sound.claim(owner, reason: .authored)

            sound.release(other)
            #expect(sound.currentOwner === owner)
            #expect(changes == [true])

            sound.release(owner)
            #expect(!sound.hasOwner)
            #expect(changes == [true, false])
            sound.release(owner)
            #expect(changes == [true, false], "a second release is not a transition")
        }

        // Fails if: the `owner === claimant` branch drops `self.reason = .user` (the later authored claim
        // would take the sound) or sets `self.reason = reason` (an authored re-claim would downgrade it).
        @Test("an owner that claims again as the user is the user's from then on, and an authored re-claim does not undo that")
        func reClaimUpgradesButNeverDowngrades() {
            let sound = SoundOwner()
            var changes: [Bool] = []
            sound.onOwnerChanged = { changes.append($0) }
            let a = FakeClaimant(sound), b = FakeClaimant(sound)
            sound.claim(a, reason: .authored)

            #expect(sound.claim(a, reason: .user))
            #expect(!sound.claim(b, reason: .authored), "upgraded to the user's")

            #expect(sound.claim(a, reason: .authored))
            #expect(!sound.claim(b, reason: .authored), "still the user's")
            #expect(changes == [true], "a re-claim is no transition")
            #expect(a.taken == 0)
        }

        // Fails if: `dropGoneOwner()` is dropped from `claim`, or `owner` is held strongly again: a user's
        // owner that is gone would refuse an authored claim for good (or the hook would hear `true` twice).
        @Test("a claim finds the sound free when its owner is gone, and the hook hears the end first")
        func claimOverGoneOwner() {
            let sound = SoundOwner()
            var changes: [Bool] = []
            sound.onOwnerChanged = { changes.append($0) }
            var gone: FakeClaimant? = FakeClaimant(sound)
            sound.claim(gone!, reason: .user)
            gone = nil
            let next = FakeClaimant(sound)

            #expect(sound.claim(next, reason: .authored), "a vanished user's choice does not refuse it")

            #expect(sound.currentOwner === next)
            #expect(changes == [true, false, true])
        }

        // Fails if: `dropGoneOwner()` is dropped from `hasOwner`: the audio session would stay playback
        // until some later claim noticed.
        @Test("asking whether the sound has an owner notices a gone one and tells the hook")
        func hasOwnerNoticesGoneOwner() {
            let sound = SoundOwner()
            var changes: [Bool] = []
            sound.onOwnerChanged = { changes.append($0) }
            var gone: FakeClaimant? = FakeClaimant(sound)
            sound.claim(gone!, reason: .authored)
            gone = nil

            #expect(!sound.hasOwner)
            #expect(!sound.hasOwner)

            #expect(changes == [true, false], "once")
        }
    }

    @MainActor
    @Suite("Sound session", .tags(.media, .unit))
    struct SoundSessionTests {
        /// A session that records what it is asked, and holds what it was last given as a real one does.
        @MainActor
        final class FakeAudioSession {
            var setting: SoundSession.Setting
            private(set) var applied: [SoundSession.Setting] = []
            private(set) var activations = 0

            init(_ setting: SoundSession.Setting) { self.setting = setting }

            var operations: SoundSession.Operations {
                SoundSession.Operations(
                    current: { self.setting },
                    apply: { self.setting = $0; self.applied.append($0) },
                    activate: { self.activations += 1 })
            }
        }

        static let systemDefault = SoundSession.Setting(category: .soloAmbient, mode: .default, options: [])
        static let ambient = SoundSession.Setting(category: .ambient, mode: .default, options: [])
        static let playback = SoundSession.Setting(category: .playback, mode: .default, options: [])
        /// A host that chose its own session.
        static let hostChoice = SoundSession.Setting(category: .playback, mode: .moviePlayback, options: [.mixWithOthers])
        static let playAndRecord = SoundSession.Setting(category: .playAndRecord, mode: .videoChat, options: [.defaultToSpeaker])
        /// An ambient session with a mode and options of its own.
        static let ambientWithMode = SoundSession.Setting(category: .ambient, mode: .moviePlayback, options: [.duckOthers])

        // Fails if: `prepare` stops moving the default `.soloAmbient` to `.ambient`.
        @Test("a session still at the system default becomes ambient, so muted videos mix with other apps")
        func defaultBecomesAmbient() {
            let audio = FakeAudioSession(Self.systemDefault)
            let session = SoundSession(operations: audio.operations)

            session.prepare()

            #expect(audio.setting == Self.ambient)
            #expect(audio.activations == 0, "ambient is not activated: nothing is audible yet")
        }

        // Fails if: the `.soloAmbient` check is dropped from `prepare`, so a host's own category is overwritten.
        @Test("a category the host chose is left alone")
        func hostCategoryIsUntouched() {
            let audio = FakeAudioSession(Self.hostChoice)
            let session = SoundSession(operations: audio.operations)

            session.prepare()

            #expect(audio.applied.isEmpty)
            #expect(audio.setting == Self.hostChoice)
        }

        // Fails if: the `prepared` guard is dropped from `prepare`: a host that goes back to the default
        // later would have it taken again at every borrow.
        @Test("only the first borrow looks at the session")
        func prepareRunsOnce() {
            let audio = FakeAudioSession(Self.systemDefault)
            let session = SoundSession(operations: audio.operations)
            session.prepare()
            audio.setting = Self.systemDefault

            session.prepare()

            #expect(audio.applied == [Self.ambient])
        }

        // Fails if: `ownerChanged(true)` stops remembering the category, or `ownerChanged(false)` stops
        // restoring the whole of it (mode and options included) and forgetting it.
        @Test("the sound getting an owner makes an ambient session playback; losing it puts the session back")
        func ownerThenRestore() {
            let audio = FakeAudioSession(Self.ambientWithMode)
            let session = SoundSession(operations: audio.operations)

            session.ownerChanged(hasOwner: true)
            #expect(audio.setting == Self.playback, "playback, default mode, no options")
            #expect(audio.activations == 1)

            session.ownerChanged(hasOwner: false)
            #expect(audio.setting == Self.ambientWithMode)

            // Forgotten: the next owner remembers what is in force then.
            audio.setting = Self.ambient
            session.ownerChanged(hasOwner: true)
            session.ownerChanged(hasOwner: false)
            #expect(audio.setting == Self.ambient)
        }

        // Fails if: the `.ambient`/`.soloAmbient` guard is dropped from `ownerChanged(true)`: the second
        // call would remember Digia's own `.playback` and the restore would leave it in force.
        @Test("a second owner call remembers nothing new")
        func rememberedOnce() {
            let audio = FakeAudioSession(Self.ambient)
            let session = SoundSession(operations: audio.operations)

            session.ownerChanged(hasOwner: true)
            session.ownerChanged(hasOwner: true)
            session.ownerChanged(hasOwner: false)

            #expect(audio.setting == Self.ambient)
        }

        // Fails if: the `.ambient`/`.soloAmbient` guard is dropped from `ownerChanged(true)`: a host that
        // chose `.playAndRecord` (a call, a recording) or its own `.playback` would be overwritten.
        @Test("a category the host chose is left alone while a video is audible, and after")
        func hostCategoryIsUntouchedWhileAudible() {
            for host in [Self.hostChoice, Self.playAndRecord] {
                let audio = FakeAudioSession(host)
                let session = SoundSession(operations: audio.operations)

                session.ownerChanged(hasOwner: true)
                session.ownerChanged(hasOwner: false)

                #expect(audio.applied.isEmpty, "\(host.category.rawValue): nothing set, nothing restored")
                #expect(audio.activations == 0)
            }
        }

        // Fails if: the `operations.current() == Self.audible` check is dropped from `ownerChanged(false)`
        // (the host's change is overwritten by the old setting), or `remembered = nil` moves inside it (a
        // later release restores a setting from before the host's change).
        @Test("a host that changed the session while a video was audible keeps its change")
        func hostChangeWhileAudibleSurvives() {
            let audio = FakeAudioSession(Self.ambient)
            let session = SoundSession(operations: audio.operations)
            session.ownerChanged(hasOwner: true)
            audio.setting = Self.playAndRecord

            session.ownerChanged(hasOwner: false)

            #expect(audio.setting == Self.playAndRecord)
            #expect(audio.applied == [Self.playback], "only Digia's own change was ever made")

            // Forgotten: playback again later (the host's own choice) is not undone by an old memory.
            audio.setting = Self.playback
            session.ownerChanged(hasOwner: false)
            #expect(audio.setting == Self.playback)
        }

        // Fails if: `sound.releaseAll()` is dropped from the pool's `release`: a torn-down pool would
        // keep the session playback, and the owner for good.
        @Test("tearing the pool down releases the sound and puts the session back")
        func poolReleaseFreesTheSound() {
            let audio = FakeAudioSession(Self.ambient)
            let pool = VideoPlayerPool(maxPlayers: 2, makeItem: { AVPlayerItem(url: $0) })
            pool.soundSession.operations = audio.operations
            let claimant = FakeClaimant(pool.sound)
            pool.sound.claim(claimant, reason: .user)
            #expect(audio.setting == Self.playback)

            pool.release()

            #expect(!pool.sound.hasOwner)
            #expect(audio.setting == Self.ambient)
        }

        // Fails if: `ownerChanged(false)` applies something when nothing was remembered.
        @Test("losing an owner that never was changes nothing")
        func restoreWithoutOwner() {
            let audio = FakeAudioSession(Self.hostChoice)
            let session = SoundSession(operations: audio.operations)

            session.ownerChanged(hasOwner: false)

            #expect(audio.applied.isEmpty)
        }

        // Fails if: `soundSession.prepare()` is dropped from `borrow`, or `prepare` runs per borrow.
        @Test("the pool prepares the session at its first borrow only")
        func poolPreparesAtFirstBorrow() {
            let audio = FakeAudioSession(Self.systemDefault)
            let pool = VideoPlayerPool(maxPlayers: 2, makeItem: { AVPlayerItem(url: $0) })
            pool.soundSession.operations = audio.operations
            #expect(audio.applied.isEmpty, "nothing before a borrow")

            _ = pool.borrow(key: "a", url: URL(string: "https://sound.test/a.mp4")!, priority: .onScreen)
            audio.setting = Self.systemDefault
            _ = pool.borrow(key: "b", url: URL(string: "https://sound.test/b.mp4")!, priority: .onScreen)

            #expect(audio.applied == [Self.ambient])
            pool.release()
        }

        // Fails if: `sound = SoundOwner(onOwnerChanged: ...)` stops reaching the session in the pool's init.
        @Test("the pool's sound owner drives the session")
        func poolSoundDrivesSession() {
            let audio = FakeAudioSession(Self.ambient)
            let pool = VideoPlayerPool(maxPlayers: 2, makeItem: { AVPlayerItem(url: $0) })
            pool.soundSession.operations = audio.operations
            let claimant = FakeClaimant(pool.sound)

            pool.sound.claim(claimant, reason: .authored)
            #expect(audio.setting == Self.playback)
            #expect(audio.activations == 1)

            pool.sound.release(claimant)
            #expect(audio.setting == Self.ambient)
        }
    }

    @MainActor
    @Suite("Video showing sound", .tags(.media, .unit), .enabled(if: testkitAvailable, testkitSkipReason))
    struct VideoShowingSoundTests {
        private let movie = EngineTestkit.workspaceURL()?
            .appendingPathComponent("testkit/mock-server/assets/movie.mp4").absoluteString ?? ""

        private func pool(size: Int = 3) -> VideoPlayerPool {
            VideoPlayerPool(maxPlayers: size, makeItem: { AVPlayerItem(url: $0) })
        }

        /// Unmuted, but at a level that is hardly heard when a test plays the movie.
        private func audible(_ key: String, priority: PoolPriority = .onScreen) -> VideoShowingSpec {
            VideoShowingSpec(url: movie, key: key, priority: priority, muted: false, volume: 0.01)
        }

        private func waitForPlayer(_ video: VideoShowing) async -> DigiaVideoPlayer? {
            _ = await waitUntilEngine { video.player != nil }
            return video.player
        }

        private func showing(_ pool: VideoPlayerPool) -> VideoShowing {
            VideoShowing(pool: pool, spinnerDelay: 10)
        }

        // Fails if: `show` stops writing the showing's own level when its hold moves up (`reRankLease` in
        // `VideoShowing.show`): the story plan driver muted the neighbour behind its back, nothing else
        // puts the authored level back, and the page plays muted with no claim. The loop is written there
        // too, on a driver that un-loops (the Android one does).
        @Test("a neighbour the plan driver muted becomes the page unmuted, looping and owning the sound")
        func aPromotedNeighbourIsUnmutedAndOwnsTheSound() async throws {
            let pool = pool()
            let video = showing(pool)
            var neighbour = audible("n", priority: .viewerNext)
            neighbour.autoplay = false
            neighbour.loop = true
            video.show(neighbour)
            let player = try #require(await waitForPlayer(video))
            let driver = StoryPlanDriver(pool: pool, warm: { _, _, _ in 0 })
            driver.update(
                actions: [.player(index: 0, priority: .viewerNext)], urlOf: { _ in movie },
                isVideoOf: { _ in true }, keyOf: { _ in "n" })
            player.setLooping(false)
            #expect(player.avPlayer.isMuted, "the driver muted it behind the showing's back")
            #expect(await waitUntilEngine { player.hasAudioTrack })

            var page = neighbour
            page.priority = .viewerPage
            page.autoplay = true
            video.show(page)

            #expect(await waitUntilEngine { video.ownsSound }, "the page claims the sound")
            #expect(!player.avPlayer.isMuted)
            #expect(player.looping)
            #expect(pool.priority(of: "n") == .viewerPage)
            video.close(); driver.cancelAll()
        }

        // Scenario 3B: the second video to start pauses the first (`PlaybackOwner`), which lets the
        // sound go itself. Fails if: the paused first keeps the sound, or is muted and told as if it
        // played on beside the second.
        @Test("a second video that starts pauses the first, which lets the sound go; the second takes it")
        func secondAudibleVideoTakesTheSound() async throws {
            let pool = pool()
            let first = showing(pool), second = showing(pool)
            var firstTold = 0, secondTold = 0
            first.onMutedByOther = { firstTold += 1 }
            second.onMutedByOther = { secondTold += 1 }

            first.show(audible("a"))
            #expect(await waitUntilEngine { first.ownsSound }, "an audible video that plays owns the sound")
            second.show(audible("b"))
            #expect(await waitUntilEngine { second.ownsSound })

            #expect(!first.ownsSound)
            #expect(first.player?.avPlayer.rate == 0, "paused, not merely muted")
            #expect(firstTold == 0)
            #expect(first.player?.avPlayer.isMuted == false, "its level is left alone for its resume")
            #expect(secondTold == 0)
            #expect(second.player?.avPlayer.isMuted == false)
            first.close(); second.close()
        }

        // Fails if: the mount stops claiming the playback before it syncs its sound (R-16,
        // `attemptBorrow(claiming:)`), or a preempted owner stops letting the sound go
        // (`playbackPreempted`): the user's owner would refuse the authored mount, which would be
        // muted and told. Scenario 3B: the mount pauses the page first, which lets the user's sound
        // go; the mount then takes it freely, and nobody is muted or told.
        @Test("an authored unmuted mount over the user's owner pauses it and ends up with the sound")
        func authoredMountRefusedWhileUserOwns() async throws {
            let pool = pool()
            let page = showing(pool), mounted = showing(pool)
            var pageTold = 0, mountedTold = 0
            page.onMutedByOther = { pageTold += 1 }
            mounted.onMutedByOther = { mountedTold += 1 }
            page.show(audible("page", priority: .viewerPage))
            #expect(await waitUntilEngine { page.ownsSound }, "a story page's claim is the user's")

            mounted.show(audible("card"))

            #expect(await waitUntilEngine { mounted.ownsSound })
            #expect(mounted.player?.avPlayer.isMuted == false)
            #expect(!page.ownsSound)
            #expect(page.player?.avPlayer.rate == 0, "the page is paused under the mount")
            #expect(pageTold == 0)
            #expect(mountedTold == 0, "never refused, so never muted")
            page.close(); mounted.close()
        }

        // #3. Fails if: `release` stops offering the sound back to the claimant it displaced, or
        // `soundReturned()` stops unmuting the player the engine muted: an inline video whose sound a
        // PiP took stayed muted after the PiP closed.
        @Test("the video that lost the sound gets it back when the one that took it closes")
        func soundReturnsWhenTheTakerCloses() async throws {
            let pool = pool()
            let inline = showing(pool), pip = showing(pool)
            inline.show(audible("inline"))
            #expect(await waitUntilEngine { inline.ownsSound })
            pip.show(audible("pip"))
            #expect(await waitUntilEngine { pip.ownsSound })
            #expect(inline.player?.avPlayer.rate == 0, "Scenario 3B: paused under the PiP")

            pip.close()

            #expect(await waitUntilEngine { inline.ownsSound }, "it resumes and takes the sound again")
            #expect(pool.sound.currentOwner != nil)
            #expect(inline.player?.avPlayer.isMuted == false)
            inline.close()
        }

        // Fails if: `silencedByOther` is not cleared when the host writes a level (`show`): a surface
        // that took the mute into its own state (a PiP's mute icon) would be unmuted behind its back.
        @Test("a video whose host took the engine's mute as its own stays muted when the sound frees")
        func hostKeptMuteStaysMuted() async throws {
            let pool = pool()
            let floater = showing(pool), other = showing(pool)
            floater.show(audible("floater"))
            #expect(await waitUntilEngine { floater.ownsSound })
            other.show(audible("other"))
            #expect(await waitUntilEngine { other.ownsSound })
            var mutedSpec = audible("floater")
            mutedSpec.muted = true
            floater.show(mutedSpec)

            other.close()

            #expect(!floater.ownsSound)
            #expect(!pool.sound.hasOwner)
            #expect(floater.player?.avPlayer.isMuted == true)
            floater.close()
        }

        // #2. Fails if: `interruptionBegan` stops muting (`setMuted(true)`), stops letting the sound go
        // first (`syncSound()`), stops telling the view (`onMutedByOther`), or stops playing again
        // (`applyPlaying(true, ...)`): another app's music paused the Digia video. AV-04: fails too if
        // `interruptionEnded` changes anything on resume (unmutes, claims the sound, re-tells the view).
        @Test("another app's audio mutes the audible video, which plays on; its end with resume changes nothing")
        func interruptionMutesAndResumeChangesNothing() async throws {
            let pool = pool()
            let video = showing(pool)
            var told = 0
            video.onMutedByOther = { told += 1 }
            video.show(audible("a"))
            #expect(await waitUntilEngine { video.ownsSound })
            let player = try #require(video.player)
            player.avPlayer.pause()  // what the system does when the session is interrupted

            video.interruptionBegan()

            #expect(player.avPlayer.isMuted)
            #expect(!pool.sound.hasOwner, "the session mixes again")
            #expect(told == 1)
            #expect(await waitUntilEngine { player.avPlayer.timeControlStatus != .paused }, "it plays on")

            video.interruptionEnded(shouldResume: true)
            try await Task.sleep(nanoseconds: 500_000_000)

            #expect(player.avPlayer.isMuted, "stays muted, in step with the view's mute icon")
            #expect(!video.ownsSound)
            #expect(!pool.sound.hasOwner, "the session stays ambient")
            #expect(player.avPlayer.timeControlStatus != .paused, "still playing")
            #expect(told == 1)
            video.close()
        }

        // AV-05. Fails if: `interruptionBegan` returns early for a muted player, so the system's pause
        // freezes it (`wantsPlaying` drops), or it reports a mute or claims the sound for it.
        @Test("a muted playing video interrupted under the host's .playback plays on, muted and silent")
        func mutedVideoPlaysOnThroughInterruption() async throws {
            let pool = pool()
            let video = showing(pool)
            var told = 0
            video.onMutedByOther = { told += 1 }
            // Looping, so the movie's end never reads as a pause while the test waits.
            video.show(VideoShowingSpec(url: movie, key: "m", loop: true, muted: true, volume: 0.01))
            let player = try #require(await waitForPlayer(video))
            #expect(await waitUntilEngine { player.avPlayer.timeControlStatus == .playing })
            player.avPlayer.pause()  // the system's pause on interruption

            video.interruptionBegan()

            #expect(await waitUntilEngine { player.avPlayer.timeControlStatus == .playing }, "it plays on")
            // Let the player's own late echo of the pause settle while the interruption still holds,
            // so it is never taken for the user's after it ends.
            _ = await waitUntilEngine(timeout: 0.3) { false }
            #expect(video.wantsPlaying)
            #expect(player.avPlayer.isMuted)
            #expect(told == 0)
            #expect(!video.ownsSound)
            #expect(!pool.sound.hasOwner)

            video.interruptionEnded(shouldResume: true)
            try await Task.sleep(nanoseconds: 500_000_000)

            #expect(player.avPlayer.isMuted, "the end does not unmute it")
            #expect(player.avPlayer.timeControlStatus != .paused, "still playing")
            #expect(video.wantsPlaying)
            #expect(told == 0)
            #expect(!pool.sound.hasOwner)
            video.close()
        }

        // AV-05. Fails if: `interruptionBegan` resumes a muted video the user had paused.
        @Test("a muted video the user paused stays paused when an interruption begins")
        func userPausedMutedVideoStaysPaused() async throws {
            let pool = pool()
            let video = showing(pool)
            video.show(VideoShowingSpec(url: movie, key: "m", muted: true, volume: 0.01))
            let player = try #require(await waitForPlayer(video))
            #expect(await waitUntilEngine { player.avPlayer.timeControlStatus != .paused })
            video.userPause()
            try await Task.sleep(nanoseconds: 1_200_000_000)

            video.interruptionBegan()
            try await Task.sleep(nanoseconds: 500_000_000)

            #expect(!video.wantsPlaying)
            #expect(player.avPlayer.timeControlStatus == .paused)
            #expect(player.avPlayer.isMuted)
            video.close()
        }

        // AV-04. Fails if: `interruptionEnded(shouldResume: false)` changes the muted, playing video.
        @Test("an interruption ending without resume changes nothing either")
        func interruptionEndWithoutResumeChangesNothing() async throws {
            let audio = OtherAudioSession(otherPlaying: false)
            let pool = pool(audio: audio)
            let video = showing(pool)
            var told = 0
            video.onMutedByOther = { told += 1 }
            video.show(audible("a"))
            #expect(await waitUntilEngine { video.ownsSound })
            #expect(audio.setting.category == .playback)
            let player = try #require(video.player)
            player.avPlayer.pause()
            video.interruptionBegan()
            #expect(audio.setting.category == .ambient)

            video.interruptionEnded(shouldResume: false)
            try await Task.sleep(nanoseconds: 500_000_000)

            #expect(player.avPlayer.isMuted)
            #expect(!pool.sound.hasOwner)
            #expect(audio.setting.category == .ambient)
            #expect(player.avPlayer.timeControlStatus != .paused)
            #expect(told == 1)
            video.close()
        }

        // AV-04. Fails if: the session goes back to `.playback` when the interruption ends with resume.
        @Test("an interruption ending with resume leaves the session ambient")
        func interruptionEndWithResumeKeepsAmbient() async throws {
            let audio = OtherAudioSession(otherPlaying: false)
            let pool = pool(audio: audio)
            let video = showing(pool)
            video.show(audible("a"))
            #expect(await waitUntilEngine { video.ownsSound })
            video.player?.avPlayer.pause()
            video.interruptionBegan()
            let applied = audio.applied.count

            video.interruptionEnded(shouldResume: true)
            try await Task.sleep(nanoseconds: 500_000_000)

            #expect(audio.setting.category == .ambient)
            #expect(audio.applied.count == applied, "no session change")
            #expect(video.player?.avPlayer.isMuted == true)
            video.close()
        }

        // #2 with #3. Fails if: `interruptionBegan` hands the sound back (`pool.sound.forgetDisplaced()`):
        // another app's music muted the PiP and unmuted the inline video it had silenced, over the music.
        @Test("another app's audio does not hand the sound back to the video a PiP silenced")
        func interruptionDoesNotHandTheSoundBack() async throws {
            let pool = pool()
            let inline = showing(pool), pip = showing(pool)
            inline.show(audible("inline"))
            #expect(await waitUntilEngine { inline.ownsSound })
            pip.show(audible("pip"))
            #expect(await waitUntilEngine { pip.ownsSound })

            pip.interruptionBegan()

            #expect(inline.player?.avPlayer.rate == 0, "Scenario 3B: paused under the PiP, so silent")
            #expect(!inline.ownsSound)
            #expect(!pool.sound.hasOwner)
            #expect(pip.player?.avPlayer.isMuted == true)
            inline.close(); pip.close()
        }

        // #2. Fails if: a video whose host set muted after the interruption is unmuted when it ends.
        @Test("a video whose host took the interruption's mute stays muted when it ends")
        func interruptionMuteTakenByHostStays() async throws {
            let pool = pool()
            let video = showing(pool)
            video.show(audible("a"))
            #expect(await waitUntilEngine { video.ownsSound })
            video.interruptionBegan()
            var muted = audible("a")
            muted.muted = true
            video.show(muted)

            video.interruptionEnded(shouldResume: true)

            #expect(video.player?.avPlayer.isMuted == true)
            #expect(!video.ownsSound)
            video.close()
        }

        /// A session whose other-app audio is switched by the test, recording what Digia asks of it.
        @MainActor
        final class OtherAudioSession {
            var setting = SoundSession.Setting(category: .soloAmbient, mode: .default, options: [])
            var otherPlaying: Bool
            private(set) var activations = 0
            private(set) var applied: [SoundSession.Setting] = []
            init(otherPlaying: Bool) { self.otherPlaying = otherPlaying }
            var operations: SoundSession.Operations {
                SoundSession.Operations(
                    current: { self.setting },
                    apply: { self.setting = $0; self.applied.append($0) },
                    activate: { self.activations += 1 },
                    isOtherAudioPlaying: { self.otherPlaying })
            }
        }

        private func pool(audio: OtherAudioSession) -> VideoPlayerPool {
            let pool = pool()
            pool.soundSession.operations = audio.operations
            return pool
        }

        // AV-03. Fails if: `syncSound` claims the sound while another app's audio plays: the session
        // went exclusive `.playback` and paused the user's music.
        @Test("another app's audio already plays: an unmuted autoplay video plays muted, the session stays ambient")
        func otherAudioMutesAutoplay() async throws {
            let audio = OtherAudioSession(otherPlaying: true)
            let pool = pool(audio: audio)
            let video = showing(pool)
            var told = 0
            video.onMutedByOther = { told += 1 }

            video.show(audible("a"))

            #expect(await waitUntilEngine { told == 1 })
            let player = try #require(video.player)
            #expect(player.avPlayer.isMuted)
            #expect(!video.ownsSound)
            #expect(!pool.sound.hasOwner)
            #expect(audio.setting.category == .ambient)
            #expect(!audio.applied.contains { $0.category == .playback })
            #expect(audio.activations == 0)
            #expect(await waitUntilEngine { player.avPlayer.timeControlStatus == .playing }, "it plays on")
            video.close()
        }

        // AV-03. Fails if: a story page (`.viewerPage`, claimed as the user's) bypasses the check.
        @Test("another app's audio already plays: a story page opened unmuted starts muted and plays")
        func otherAudioMutesStoryPage() async throws {
            let audio = OtherAudioSession(otherPlaying: true)
            let pool = pool(audio: audio)
            let page = showing(pool)
            var told = 0
            page.onMutedByOther = { told += 1 }

            page.show(audible("page", priority: .viewerPage))

            #expect(await waitUntilEngine { told == 1 })
            let player = try #require(page.player)
            #expect(player.avPlayer.isMuted)
            #expect(!pool.sound.hasOwner)
            #expect(audio.setting.category == .ambient)
            #expect(audio.activations == 0)
            #expect(await waitUntilEngine { player.avPlayer.timeControlStatus == .playing })
            page.close()
        }

        // AV-03. Fails if: the video is unmuted (or the session changed) when the other app stops.
        @Test("the other app's audio stopping later leaves the muted video muted and playing")
        func otherAudioStoppingChangesNothing() async throws {
            let audio = OtherAudioSession(otherPlaying: true)
            let pool = pool(audio: audio)
            let video = showing(pool)
            var told = 0
            video.onMutedByOther = { told += 1 }
            video.show(audible("a"))
            #expect(await waitUntilEngine { told == 1 })
            let player = try #require(video.player)
            #expect(await waitUntilEngine { player.avPlayer.timeControlStatus == .playing })

            audio.otherPlaying = false
            video.interruptionEnded(shouldResume: true)
            try await Task.sleep(nanoseconds: 500_000_000)

            #expect(player.avPlayer.isMuted)
            #expect(player.avPlayer.timeControlStatus != .paused)
            #expect(!pool.sound.hasOwner)
            #expect(audio.setting.category == .ambient)
            #expect(told == 1)
            video.close()
        }

        // AV-03. Fails if: the check fires with no other audio: Digia videos would never get sound.
        @Test("no other app's audio: an unmuted autoplay video takes the session and plays with sound")
        func noOtherAudioKeepsSound() async throws {
            let audio = OtherAudioSession(otherPlaying: false)
            let pool = pool(audio: audio)
            let video = showing(pool)
            var told = 0
            video.onMutedByOther = { told += 1 }

            video.show(audible("a"))

            #expect(await waitUntilEngine { video.ownsSound })
            #expect(video.player?.avPlayer.isMuted == false)
            #expect(audio.setting.category == .playback)
            #expect(audio.activations == 1)
            #expect(told == 0)
            video.close()
        }

        // AV-03. Fails if: the user's own unmute is refused while other audio plays.
        @Test("another app's audio plays: the user's unmute still takes the sound")
        func userUnmuteTakesSoundOverOtherAudio() async throws {
            let audio = OtherAudioSession(otherPlaying: true)
            let pool = pool(audio: audio)
            let video = showing(pool)
            var told = 0
            video.onMutedByOther = { told += 1 }
            video.show(audible("a"))
            #expect(await waitUntilEngine { told == 1 })
            let player = try #require(video.player)

            player.setMuted(false)  // the view's own control: the user's level change

            #expect(await waitUntilEngine { video.ownsSound })
            #expect(audio.setting.category == .playback)
            video.close()
        }

        // Fails if: `syncSound` stops letting go of the sound when the player is paused.
        @Test("pausing the owner lets go of the sound, and leaves its player's level alone")
        func pausingTheOwnerReleases() async throws {
            let pool = pool()
            let video = showing(pool)
            video.show(audible("a"))
            #expect(await waitUntilEngine { video.ownsSound })

            video.setPlaying(false)

            #expect(!video.ownsSound)
            #expect(!pool.sound.hasOwner)
            #expect(video.player?.avPlayer.isMuted == false)
            video.close()
        }

        // Fails if: `releaseSound()` is dropped from `releaseLease`: a closed showing would own the sound
        // for good, and the audio session would stay playback.
        @Test("closing the owner lets go of the sound")
        func closingTheOwnerReleases() async throws {
            let pool = pool()
            let video = showing(pool)
            video.show(audible("a"))
            #expect(await waitUntilEngine { video.ownsSound })

            video.close()

            #expect(!pool.sound.hasOwner)
        }

        // Fails if: the `isOwnWrite` guard is dropped from `levelChangedVolume` (the showing's own write
        // would count as the user's, so the owner would become the user's and keep the sound against
        // the authored video below).
        @Test("a showing's own level write is not the user's: an authored owner can still lose the sound")
        func ownWriteIsNotTheUsers() async throws {
            let pool = pool()
            let first = showing(pool), second = showing(pool)
            var firstTold = 0
            first.onMutedByOther = { firstTold += 1 }
            first.show(audible("a"))
            #expect(await waitUntilEngine { first.ownsSound })
            // An update of the level that is not turning the sound on: `show` writes it itself.
            first.show(VideoShowingSpec(url: movie, key: "a", muted: false, volume: 0.02))

            #expect(pool.sound.heldReason == .authored, "the showing's own write did not make it the user's")
            #expect(firstTold == 0)
            second.show(audible("b"))

            #expect(await waitUntilEngine { second.ownsSound })
            #expect(pool.sound.heldReason == .authored)
            first.close(); second.close()
        }

        // Fails if: `levelChangedVolume` stops treating a level not written by a showing as the user's, or
        // maps it to an authored claim (refused here, because the page owns for the user).
        // (Scenario 3B: two videos no longer play side by side, so the claim's reason is read off the
        // owner instead of a story page losing to it.)
        @Test("an unmute made by anyone but the showing is the user's: it claims the sound as the user's")
        func controlsUnmuteIsTheUsers() async throws {
            let pool = pool()
            let card = showing(pool)
            card.show(VideoShowingSpec(url: movie, key: "card", muted: true, volume: 0.01))
            let cardPlayer = try #require(card.player)
            #expect(await waitUntilEngine { cardPlayer.avPlayer.timeControlStatus != .paused })
            #expect(!card.ownsSound)

            // The Flutter controls' mute button writes the player.
            cardPlayer.setMuted(false)

            #expect(card.ownsSound)
            #expect(pool.sound.heldReason == .user)
            card.close()
        }

        // SO-05, SO-10, UP-04. Fails if: `DigiaVideoPlayer` stops observing `isMuted` straight on its
        // `AVPlayer` (AVKit's mute button never calls `setMuted`): the unmuted card would play
        // beside the page, and a mute would leave it owning the sound.
        @Test("AVKit's mute button writing the AVPlayer is the user's: an unmute takes the sound, a mute lets it go")
        func avKitMuteButtonIsTheUsers() async throws {
            let pool = pool()
            let card = showing(pool)
            card.show(VideoShowingSpec(url: movie, key: "card", muted: true, volume: 0.01))
            let cardPlayer = try #require(card.player)
            #expect(await waitUntilEngine { cardPlayer.avPlayer.timeControlStatus != .paused })

            cardPlayer.avPlayer.isMuted = false

            // Taken once it lasts (`externalSettleDelay`), as the user's.
            #expect(await waitUntilEngine { card.ownsSound })
            #expect(pool.sound.heldReason == .user)

            cardPlayer.avPlayer.isMuted = true

            #expect(await waitUntilEngine { !card.ownsSound })
            #expect(!pool.sound.hasOwner)
            card.close()
        }

        /// `a` unmuted by the user (owns as the user's) and `b` unmuted but paused by the user: the
        /// UP-01 setup.
        private func userOwnsWhileUnmutedPaused(_ pool: VideoPlayerPool) async throws
            -> (a: VideoShowing, b: VideoShowing, bPlayer: DigiaVideoPlayer)
        {
            let a = showing(pool), b = showing(pool)
            b.show(audible("b"))
            #expect(await waitUntilEngine { b.ownsSound })
            b.userPause()
            let bPlayer = try #require(b.player)
            #expect(await waitUntilEngine { bPlayer.avPlayer.timeControlStatus == .paused && !b.ownsSound })
            a.show(VideoShowingSpec(url: movie, key: "a", muted: true, volume: 0.01))
            let aPlayer = try #require(a.player)
            #expect(await waitUntilEngine { aPlayer.avPlayer.timeControlStatus != .paused })
            a.show(audible("a"))
            #expect(a.ownsSound)
            #expect(pool.sound.heldReason == .user)
            return (a, b, bPlayer)
        }

        // AVPlayer reports the rates written while it starts again some 20 ms later (a pause, a play,
        // a pause read back as 0 → 1 → 0). Fails if: a start the player did not write inline is taken
        // for AVKit's play before it settles (`nativeChanged`): the late 0 → 1 would be a `userPlay`,
        // and the video the surface paused would play and take the user's sound.
        @Test("the engine's own pause and play reported late are no AVKit play")
        func replayedOwnRateIsNoUserPlay() async throws {
            let pool = pool()
            let owner = showing(pool), other = showing(pool)
            owner.show(VideoShowingSpec(url: movie, key: "owner", muted: true, volume: 0.01))
            let ownerPlayer = try #require(owner.player)
            #expect(await waitUntilEngine { ownerPlayer.avPlayer.timeControlStatus != .paused })
            owner.show(audible("owner"))
            #expect(pool.sound.heldReason == .user)

            other.show(audible("other"))
            let otherPlayer = try #require(other.player)
            #expect(await waitUntilEngine { otherPlayer.avPlayer.timeControlStatus != .paused })
            other.setPlaying(false)
            other.setPlaying(true)
            other.setPlaying(false)
            _ = await waitUntilEngine(timeout: 1) { false }

            #expect(otherPlayer.avPlayer.timeControlStatus == .paused)
            #expect(!other.wantsPlaying)
            #expect(owner.ownsSound)
            #expect(!ownerPlayer.avPlayer.isMuted)
            owner.close(); other.close()
        }

        // UP-01. Fails if: `DigiaVideoPlayer` stops observing `rate` (AVKit's play button never calls
        // `play()`), or `videoPlayerPlayedByOther` stops calling `userPlay`, or a showing claims while
        // that play settles (`hasUnsettledNativeChange`): B's claim would be authored, refused by A's
        // user claim, and B muted as it starts.
        @Test("AVKit's play on a paused unmuted video is the user's: it takes the sound from the user's owner")
        func avKitPlayIsTheUsers() async throws {
            let pool = pool()
            let (a, b, bPlayer) = try await userOwnsWhileUnmutedPaused(pool)
            var aTold = 0, bTold = 0
            a.onMutedByOther = { aTold += 1 }
            b.onMutedByOther = { bTold += 1 }

            // What AVKit's play button does.
            bPlayer.avPlayer.play()

            #expect(await waitUntilEngine { b.ownsSound })
            #expect(pool.sound.heldReason == .user)
            #expect(!a.ownsSound)
            #expect(a.player?.avPlayer.rate == 0, "Scenario 3B: the user's play pauses A")
            #expect(aTold == 0)
            #expect(bTold == 0)
            #expect(!bPlayer.avPlayer.isMuted)
            a.close(); b.close()
        }

        // SO-04, UP-04. AVPlayer reports a level written while it starts again some 20 ms later, its
        // getter passing through the values written before (here the unmute before the mute). Fails
        // if: `DigiaVideoPlayer` takes a level change it did not write inline for someone else's
        // before it settles: the refused video's own unmute-then-mute reads as the user's unmute
        // and takes the sound from the user's owner, which nobody then hears.
        //
        // Scenario 3B: a Digia video that owns the sound is paused by the next one to start, and
        // lets the sound go, so no showing of the pool is ever refused by another one that plays.
        // The user's owner here is a claimant beside the videos (not on the playback stack), so the
        // refusal, and the replay this test is about, still happen.
        @Test("a refused video muted by its surface as it starts never takes the user's sound")
        func replayedOwnLevelIsNotTheUsers() async throws {
            let pool = pool()
            let owner = FakeClaimant(pool.sound)
            #expect(pool.sound.claim(owner, reason: .user))
            let refused = showing(pool)
            var refusedTold = 0
            refused.onMutedByOther = { refusedTold += 1 }

            // The PiP: authored unmuted, refused as it starts; its surface then shows it muted.
            refused.show(audible("refused"))
            let refusedPlayer = try #require(refused.player)
            #expect(await waitUntilEngine { refusedTold == 1 })
            #expect(refusedPlayer.avPlayer.isMuted, "refused: the engine mutes it")
            refused.show(VideoShowingSpec(url: movie, key: "refused", muted: true, volume: 0.01))
            _ = await waitUntilEngine(timeout: 1) { false }

            #expect(pool.sound.currentOwner === owner, "the user's owner keeps the sound")
            #expect(pool.sound.heldReason == .user)
            #expect(owner.taken == 0, "it is never taken from the user's owner")
            #expect(!refused.ownsSound)
            #expect(refusedPlayer.avPlayer.isMuted)
            #expect(refusedTold == 1)
            #expect(refusedPlayer.avPlayer.timeControlStatus != .paused, "it plays on, muted")
            refused.close()
            pool.sound.release(owner)
        }

        // Fails if: `applyPlayState` writes the rate outside `writeRate`: the engine's own resume would
        // be taken for AVKit's play and claim as the user's (`userPlay`). Scenario 3B: B's resume
        // pauses A, which lets its sound go, and B takes it, as authored, never as the user's.
        @Test("the engine's own resume is no AVKit play: it pauses the user's owner and claims as authored")
        func engineResumeIsNotTheUsers() async throws {
            let pool = pool()
            let (a, b, bPlayer) = try await userOwnsWhileUnmutedPaused(pool)
            let aPlayer = try #require(a.player)
            var aTold = 0, bTold = 0
            a.onMutedByOther = { aTold += 1 }
            b.onMutedByOther = { bTold += 1 }

            b.setPlaying(true)

            #expect(await waitUntilEngine { b.ownsSound })
            // Past `externalSettleDelay`: a resume taken late for AVKit's play would be the user's now.
            _ = await waitUntilEngine(timeout: 1) { false }
            #expect(b.ownsSound)
            #expect(pool.sound.heldReason == .authored, "the engine's own resume is authored, not the user's")
            #expect(!a.ownsSound)
            #expect(aPlayer.avPlayer.rate == 0, "Scenario 3B: B's resume pauses A")
            #expect(a.wantsPlaying, "A is preempted, not paused by the user")
            #expect(!bPlayer.avPlayer.isMuted)
            #expect(!aPlayer.avPlayer.isMuted)
            #expect(aTold == 0)
            #expect(bTold == 0)
            a.close(); b.close()
        }

        // Fails if: `soundTurnedOn` in `show` stops seeing muted true to false, or is not passed to
        // `syncSound(userAction:)`: the claim would be authored, not the user's, so a story page's
        // claim could take it. Scenario 3B: a story page pauses the card instead of refusing it, so
        // the reason the sound is held for is what this checks.
        @Test("a spec update that turns the sound on is the user's choice")
        func unmutingUpdateIsTheUsers() async throws {
            let pool = pool()
            let card = showing(pool)
            var cardTold = 0
            card.onMutedByOther = { cardTold += 1 }
            card.show(VideoShowingSpec(url: movie, key: "card", muted: true, volume: 0.01))
            let cardPlayer = try #require(card.player)
            #expect(await waitUntilEngine { cardPlayer.avPlayer.timeControlStatus != .paused })

            card.show(audible("card"))

            #expect(card.ownsSound)
            #expect(pool.sound.heldReason == .user)
            #expect(cardTold == 0)
            card.close()
        }

        // Fails if: `silencePlayer` stops skipping the mute when the owner holds the same player, or the
        // own-write flag becomes per showing: the card would silence the page's player, or take the
        // sound from the page through the page's own level write.
        @Test("a rail card that shares its player with the story page does not silence the page")
        func sharedPlayerStaysAudibleForItsOwner() async throws {
            let pool = pool()
            let card = showing(pool), page = showing(pool)
            var cardTold = 0
            card.onMutedByOther = { cardTold += 1 }
            card.show(VideoShowingSpec(url: movie, key: "card", muted: true, volume: 0.01))
            let player = try #require(card.player)
            #expect(await waitUntilEngine { player.avPlayer.timeControlStatus == .playing })

            // The story page takes the card's player over and unmutes it.
            page.show(audible("card", priority: .viewerPage))
            #expect(page.player === player)
            #expect(page.ownsSound)
            #expect(!card.ownsSound)
            #expect(cardTold == 0, "the page's own write is not a user change on the card")

            // The card looks at the sound again: refused, and it leaves the shared player alone.
            card.setPlaying(true)
            #expect(cardTold == 1)
            #expect(!player.avPlayer.isMuted)
            #expect(page.ownsSound)
            card.close(); page.close()
        }

        // Fails if: the same-player check is dropped from `soundTaken(by:)`: the page that hands the sound on
        // to its replay (or the next view of one player) mutes the player they share and reports
        // `onMutedByOther`, so a story viewer with sound on shows muted and plays silently.
        @Test("the sound moving to another showing of the same player mutes nothing and tells nobody")
        func soundMovingOnTheSamePlayerMutesNothing() async throws {
            let pool = pool()
            let old = showing(pool), replay = showing(pool)
            var oldTold = 0
            old.onMutedByOther = { oldTold += 1 }
            old.show(audible("page", priority: .viewerPage))
            #expect(await waitUntilEngine { old.ownsSound })
            let player = try #require(old.player)

            // The replay mounts before the old page lets go: the same key, so the same player.
            replay.show(audible("page", priority: .viewerPage))

            #expect(replay.player === player)
            #expect(replay.ownsSound)
            #expect(!old.ownsSound)
            #expect(oldTold == 0)
            #expect(!player.avPlayer.isMuted, "the sound goes on, on that player")
            old.close()
            #expect(replay.ownsSound, "the old page closing changes nothing")
            replay.close()
        }

        // Fails if: `releaseSound(handingOver: true)` in `releaseLease` stops asking the other showings of the
        // player: the owner's close frees the sound while the player stays audible, and the authored
        // video below claims it as if free, so two Digia videos are heard at once.
        @Test("an owner that gives up a shared player hands the sound to the showing still playing it")
        func closingTheOwnerHandsTheSoundToTheOtherShowing() async throws {
            let pool = pool()
            let page = showing(pool), joined = showing(pool), other = showing(pool)
            var otherTold = 0
            joined.onMutedByOther = {}
            other.onMutedByOther = { otherTold += 1 }
            page.show(audible("shared", priority: .viewerPage))
            #expect(await waitUntilEngine { page.ownsSound })
            joined.show(audible("shared"))
            let shared = try #require(page.player)
            #expect(joined.player === shared, "joined the page's player, refused the sound (the page owns it for the user)")
            #expect(!joined.ownsSound)

            page.close()

            #expect(joined.ownsSound, "handed over in the same turn")
            #expect(pool.sound.heldReason == .user, "for the user's choice, as the page held it")
            other.show(audible("other"))
            // Scenario 3B: the joined showing never let the shared player play unowned. The other
            // video now pauses it, so the sound passes to the other, never to two at once.
            #expect(await waitUntilEngine { other.ownsSound })
            #expect(shared.avPlayer.rate == 0 && !joined.ownsSound)
            #expect(other.player?.avPlayer.isMuted == false)
            joined.close(); other.close()
        }

        // Fails if: `applyPlaying(_, byUser: true)` stops being a user's action, or `userPlayed` is not kept for
        // the claim that comes when the item is ready: the card's claim would be authored and refused by the page.
        @Test("a play from the view's controls is the user's choice and takes the sound from a story page")
        func userPlayIsTheUsers() async throws {
            let pool = pool()
            let page = showing(pool), card = showing(pool)
            var pageTold = 0, cardTold = 0
            page.onMutedByOther = { pageTold += 1 }
            card.onMutedByOther = { cardTold += 1 }
            page.show(audible("page", priority: .viewerPage))
            #expect(await waitUntilEngine { page.ownsSound })
            card.show(VideoShowingSpec(url: movie, key: "card", muted: false, volume: 0.01, autoplay: false))
            #expect(!card.ownsSound)

            card.userPlay()

            #expect(await waitUntilEngine { card.ownsSound })
            #expect(pool.sound.heldReason == .user)
            #expect(!page.ownsSound)
            #expect(page.player?.avPlayer.rate == 0, "Scenario 3B: the page pauses under the card")
            #expect(pageTold == 0)
            #expect(cardTold == 0)
            page.close(); card.close()
        }

        // Fails if: `syncSound(userAction: byUser && playing)` in `applyPlaying` stops asking again for an owner that
        // is already playing: an authored owner would stay authored, and the next authored claim would take the
        // sound. Scenario 3B: a Digia video mounted next pauses the card instead (it lets the sound go and the
        // mount takes it, nobody muted), so the authored claim is made by a claimant beside the videos.
        @Test("a play from the controls makes an authored owner the user's")
        func userPlayUpgradesAnAuthoredOwner() async throws {
            let pool = pool()
            let card = showing(pool), mounted = showing(pool)
            var cardTold = 0, mountedTold = 0
            card.onMutedByOther = { cardTold += 1 }
            mounted.onMutedByOther = { mountedTold += 1 }
            card.show(audible("card"))
            #expect(await waitUntilEngine { card.ownsSound })
            #expect(pool.sound.heldReason == .authored)
            let cardPlayer = try #require(card.player)

            card.userPlay()

            #expect(pool.sound.heldReason == .user)
            let authored = FakeClaimant(pool.sound)
            #expect(!pool.sound.claim(authored, reason: .authored), "an authored claim is refused now")
            #expect(card.ownsSound)
            #expect(!cardPlayer.avPlayer.isMuted)
            #expect(cardTold == 0)

            // Scenario 3B: a mount pauses the card, which lets the sound go; the mount takes it.
            mounted.show(audible("mounted"))
            #expect(await waitUntilEngine { mounted.ownsSound })
            #expect(!card.ownsSound)
            #expect(cardPlayer.avPlayer.rate == 0, "the card pauses under the mount")
            #expect(cardTold == 0)
            #expect(mountedTold == 0)
            card.close(); mounted.close()
        }

        /// The movie's picture with no audio track, served for `silentURL`.
        private let silentURL = URL(string: "https://sound.test/silent.mp4")!

        private func silentComposition() async throws -> AVMutableComposition {
            let asset = AVURLAsset(url: URL(string: movie)!)
            let picture = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let duration = try await asset.load(.duration)
            let composition = AVMutableComposition()
            let track = try #require(
                composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: picture, at: .zero)
            return composition
        }

        // Fails if: `$0.hasAudioTrack` is dropped from `syncSound`: the silent video, unmuted and playing,
        // would take the sound from the one that talks, and mute it.
        @Test("a video with no audio track never takes the sound")
        func videoWithoutAudioTrackDoesNotTakeTheSound() async throws {
            let composition = try await silentComposition()
            let silentURL = silentURL
            let pool = VideoPlayerPool(maxPlayers: 3, makeItem: { url in
                url == silentURL ? AVPlayerItem(asset: composition) : AVPlayerItem(url: url)
            })
            let talker = showing(pool), silent = showing(pool)
            var talkerTold = 0, silentTold = 0
            talker.onMutedByOther = { talkerTold += 1 }
            silent.onMutedByOther = { silentTold += 1 }
            talker.show(audible("talker"))
            #expect(await waitUntilEngine { talker.ownsSound })

            silent.show(VideoShowingSpec(url: silentURL.absoluteString, key: "silent", muted: false, volume: 0.01))
            let silentPlayer = try #require(silent.player)
            #expect(await waitUntilEngine {
                silentPlayer.avPlayer.currentItem?.status == .readyToPlay && silentPlayer.avPlayer.timeControlStatus != .paused
            }, "the silent video is ready and playing")
            _ = await waitUntilEngine(timeout: 0.3) { false }

            #expect(!silentPlayer.hasAudioTrack)
            #expect(talker.player?.hasAudioTrack == true)
            #expect(!silent.ownsSound)
            #expect(talkerTold == 0 && silentTold == 0)
            #expect(talker.player?.avPlayer.isMuted == false)
            // Scenario 3B: the talker is paused under the silent video; it gets the sound back when
            // the silent one leaves.
            #expect(!talker.ownsSound)
            silent.close()
            #expect(await waitUntilEngine { talker.ownsSound })
            talker.close(); silent.close()
        }

        // Fails if: `stallTimedOut` stops releasing, `stallTask?.cancel()` is dropped from `timeControlChanged` (the
        // short stall's timer would still fire), or the re-claim drops `keeping: reason` (the user's
        // choice would come back as an authored one).
        @Test("a stall of the delay gives the sound back and it is taken again, as before, when playback goes on; a shorter one keeps it")
        func longStallGivesTheSoundBack() async throws {
            let pool = pool()
            let video = VideoShowing(pool: pool, spinnerDelay: 10, stallReleaseDelay: 0.3)
            video.show(audible("a"))
            #expect(await waitUntilEngine { video.ownsSound })
            video.userPlay()
            #expect(pool.sound.heldReason == .user)

            video.timeControlChanged(stalled: true)
            video.timeControlChanged(stalled: false)
            #expect(await waitUntilEngine(timeout: 0.6) { !video.ownsSound } == false, "a short stall keeps the sound")

            video.timeControlChanged(stalled: true)
            #expect(await waitUntilEngine(timeout: 3) { !video.ownsSound }, "a stall of the delay gives it back")
            #expect(!pool.sound.hasOwner)
            video.setPlaying(true)
            #expect(!video.ownsSound, "and nothing takes it again while it waits")

            video.timeControlChanged(stalled: false)

            #expect(video.ownsSound)
            #expect(pool.sound.heldReason == .user, "for the reason it gave it up with")
            video.close()
        }
    }
}
