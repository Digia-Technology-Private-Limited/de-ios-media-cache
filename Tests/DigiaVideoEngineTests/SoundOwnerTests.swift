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
    private let sound: SoundOwner

    init(_ sound: SoundOwner) { self.sound = sound }

    func soundTaken() {
        taken += 1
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

        // Fails if: `previous.soundTaken()` is not called, is called before `owner = claimant`, or the
        // hook fires on a hand-over (changes would be [true, false, true]).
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
        @Test("the sound getting an owner makes the session playback; losing it puts the host's session back")
        func ownerThenRestore() {
            let audio = FakeAudioSession(Self.hostChoice)
            let session = SoundSession(operations: audio.operations)

            session.ownerChanged(hasOwner: true)
            #expect(audio.setting == Self.playback, "playback, default mode, no options")
            #expect(audio.activations == 1)

            session.ownerChanged(hasOwner: false)
            #expect(audio.setting == Self.hostChoice)

            // Forgotten: the next owner remembers what is in force then.
            audio.setting = Self.ambient
            session.ownerChanged(hasOwner: true)
            session.ownerChanged(hasOwner: false)
            #expect(audio.setting == Self.ambient)
        }

        // Fails if: `if remembered == nil` is dropped from `ownerChanged(true)`: the second call would
        // remember `.playback` and the restore would leave it in force.
        @Test("a second owner call remembers nothing new")
        func rememberedOnce() {
            let audio = FakeAudioSession(Self.ambient)
            let session = SoundSession(operations: audio.operations)

            session.ownerChanged(hasOwner: true)
            session.ownerChanged(hasOwner: true)
            session.ownerChanged(hasOwner: false)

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

        private func showing(_ pool: VideoPlayerPool) -> VideoShowing {
            VideoShowing(pool: pool, spinnerDelay: 10)
        }

        // Fails if: `claim` does not tell the previous owner, or `soundTaken()` does not mute the held
        // player and report `onMutedByOther`.
        @Test("a second video that becomes audible takes the sound; the first is muted and told")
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
            #expect(firstTold == 1)
            #expect(first.player?.avPlayer.isMuted == true)
            #expect(secondTold == 0)
            #expect(second.player?.avPlayer.isMuted == false)
            first.close(); second.close()
        }

        // Fails if: the `.authored`/`.user` refusal is lost (`claim`), or the refusal stops muting the
        // player and calling `onMutedByOther` (`syncSound`).
        @Test("an authored unmuted mount while the user's choice owns the sound stays muted and is told")
        func authoredMountRefusedWhileUserOwns() async throws {
            let pool = pool()
            let page = showing(pool), mounted = showing(pool)
            var pageTold = 0, mountedTold = 0
            page.onMutedByOther = { pageTold += 1 }
            mounted.onMutedByOther = { mountedTold += 1 }
            page.show(audible("page", priority: .viewerPage))
            #expect(await waitUntilEngine { page.ownsSound }, "a story page's claim is the user's")

            mounted.show(audible("card"))

            #expect(await waitUntilEngine { mountedTold == 1 })
            #expect(mounted.player?.avPlayer.isMuted == true)
            #expect(!mounted.ownsSound)
            #expect(page.ownsSound)
            #expect(pageTold == 0)
            #expect(page.player?.avPlayer.isMuted == false)
            page.close(); mounted.close()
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

            second.show(audible("b"))

            #expect(await waitUntilEngine { second.ownsSound }, "authored takes from authored")
            #expect(firstTold == 1)
            first.close(); second.close()
        }

        // Fails if: `levelChangedVolume` stops treating a level not written by a showing as the user's, or
        // maps it to an authored claim (refused here, because the page owns for the user).
        @Test("an unmute made by anyone but the showing is the user's: it takes the sound from a story page")
        func controlsUnmuteIsTheUsers() async throws {
            let pool = pool()
            let page = showing(pool), card = showing(pool)
            var pageTold = 0
            page.onMutedByOther = { pageTold += 1 }
            page.show(audible("page", priority: .viewerPage))
            card.show(VideoShowingSpec(url: movie, key: "card", muted: true, volume: 0.01))
            #expect(await waitUntilEngine { page.ownsSound })
            let cardPlayer = try #require(card.player)
            #expect(await waitUntilEngine { cardPlayer.avPlayer.timeControlStatus != .paused })

            // The Flutter controls' mute button writes the player.
            cardPlayer.setMuted(false)

            #expect(card.ownsSound)
            #expect(!page.ownsSound)
            #expect(pageTold == 1)
            page.close(); card.close()
        }

        // Fails if: `soundTurnedOn` in `show` stops seeing muted true to false, or is not passed to
        // `syncSound(userAction:)`: the claim would be authored and refused by the page, the card muted again.
        @Test("a spec update that turns the sound on is the user's choice and takes the sound from a story page")
        func unmutingUpdateIsTheUsers() async throws {
            let pool = pool()
            let page = showing(pool), card = showing(pool)
            var pageTold = 0, cardTold = 0
            page.onMutedByOther = { pageTold += 1 }
            card.onMutedByOther = { cardTold += 1 }
            page.show(audible("page", priority: .viewerPage))
            card.show(VideoShowingSpec(url: movie, key: "card", muted: true, volume: 0.01))
            #expect(await waitUntilEngine { page.ownsSound })
            let cardPlayer = try #require(card.player)
            #expect(await waitUntilEngine { cardPlayer.avPlayer.timeControlStatus != .paused })

            card.show(audible("card"))

            #expect(card.ownsSound)
            #expect(!page.ownsSound)
            #expect(pageTold == 1)
            #expect(cardTold == 0)
            page.close(); card.close()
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
    }
}
