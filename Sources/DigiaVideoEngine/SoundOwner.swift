import Foundation

/// Something that can hold the sound: it is told when another claimant takes it.
@MainActor
public protocol SoundClaimant: AnyObject {
    /// `newOwner` took the sound. Called after the new owner is set, so asking `SoundOwner` from
    /// inside it already sees the new owner.
    func soundTaken(by newOwner: SoundClaimant)

    /// The owner that took the sound from this claimant, or was refused to it, let go. True when this
    /// claimant makes sound again and so owns it; it is already the owner while asked. It must not
    /// claim from inside. The default declines.
    func soundReturned() -> Bool
}

public extension SoundClaimant {
    func soundReturned() -> Bool { false }
}

/// Which Digia video makes sound: at most one at a time (`VideoPlayerPool.sound`). A video that
/// becomes audible claims the sound; the claimant that held it is told and mutes itself.
///
/// - A claim for a reason of `.user` (a tap, the story viewer's own page) takes the sound from any
///   owner.
/// - A claim for `.authored` (a mount, autoplay, a resume) takes it only from an `.authored` owner,
///   so a video that starts by itself never silences the one the user just turned on. It is refused
///   instead, and the claimant stays muted.
///
/// When the owner lets go, the sound goes back to the claimant it last took it from or refused, if
/// that one still wants it (`soundReturned`): a PiP that took an inline video's sound gives it back
/// when it closes.
///
/// The owner is held until it calls `release`, so a claimant must release when it stops being
/// audible or lets go of its player. It is held weakly: a claimant that is gone counts as no owner,
/// so the sound is never kept by something that cannot release it. Main thread only. Never throws;
/// claimants are compared by identity.
@MainActor
public final class SoundOwner {
    public enum Reason: Sendable, Equatable {
        /// The user asked for the sound.
        case user
        /// The content or the host did: a mount, autoplay, a resume.
        case authored
    }

    private weak var owner: SoundClaimant?
    private var reason: Reason = .authored
    /// The claimant the owner last took the sound from or was refused to, and why it held or
    /// asked: offered the sound back when the owner lets go.
    private weak var displaced: SoundClaimant?
    private var displacedReason: Reason = .authored
    /// `onOwnerChanged(true)` was sent and `false` was not yet: a weak owner that is gone says
    /// nothing by itself.
    private var announced = false
    private var ownWrites = 0

    /// Called when the sound goes from nobody to somebody (`true`) and back (`false`), and only
    /// then, not when it passes from one claimant to another. The pool's audio session follows it.
    public var onOwnerChanged: (@MainActor (_ hasOwner: Bool) -> Void)?

    public nonisolated init(onOwnerChanged: (@MainActor (_ hasOwner: Bool) -> Void)? = nil) {
        self.onOwnerChanged = onOwnerChanged
    }

    public var hasOwner: Bool {
        dropGoneOwner()
        return owner != nil
    }

    /// Asks for the sound. True when `claimant` owns it afterwards. A claimant that already owns it
    /// keeps it, and a `.user` claim then makes it a `.user` ownership.
    @discardableResult
    public func claim(_ claimant: SoundClaimant, reason: Reason) -> Bool {
        dropGoneOwner()
        if owner === claimant {
            if reason == .user { self.reason = .user }
            return true
        }
        if displaced === claimant { displaced = nil }
        guard let previous = owner else {
            owner = claimant
            self.reason = reason
            announced = true
            VideoEngineDebug.log("sound claimed (\(reason)), nobody held it")
            onOwnerChanged?(true)
            return true
        }
        if self.reason == .user, reason == .authored {
            VideoEngineDebug.log("sound claim (authored) refused: the user's owner keeps it")
            displaced = claimant
            displacedReason = reason
            return false
        }
        VideoEngineDebug.log("sound taken (\(reason)) from the previous (\(self.reason)) owner")
        displaced = previous
        displacedReason = self.reason
        // The new owner first: the previous one's reaction may ask who owns the sound.
        owner = claimant
        self.reason = reason
        previous.soundTaken(by: claimant)
        return true
    }

    /// Another app took the sound: the next `release` frees it instead of handing it back to the
    /// claimant displaced.
    func forgetDisplaced() {
        displaced = nil
    }

    /// `claimant` lets go. Nothing happens unless it is the owner. The claimant it displaced is
    /// offered the sound first, so the sound passes to it without going free.
    public func release(_ claimant: SoundClaimant) {
        guard owner === claimant else {
            if displaced === claimant { displaced = nil }
            return
        }
        if let back = displaced, back !== claimant {
            displaced = nil
            owner = back
            reason = displacedReason
            if back.soundReturned() { return }
        }
        owner = nil
        announced = false
        VideoEngineDebug.log("sound released: nobody owns it")
        onOwnerChanged?(false)
    }

    /// The pool is torn down: nobody owns the sound any more, whoever held it.
    func releaseAll() {
        owner = nil
        displaced = nil
        dropGoneOwner()
    }

    /// An owner that has gone (its showing was deallocated without releasing) is no owner.
    private func dropGoneOwner() {
        guard announced, owner == nil else { return }
        announced = false
        onOwnerChanged?(false)
    }

    // MARK: - Showings of one pool

    /// The owner, for a showing to tell whether it shares its player with it.
    var currentOwner: SoundClaimant? { owner }

    /// Why the owner holds the sound; nil when nobody does.
    var heldReason: Reason? { owner == nil ? nil : reason }

    /// A showing is writing a player's volume or mute itself: no showing of this pool takes the
    /// change for the user's. Shared by all of them, because two showings can hold one player (a
    /// rail card and the story page that took it over).
    var isOwnWrite: Bool { ownWrites > 0 }

    func ownWrite(_ body: () -> Void) {
        ownWrites += 1
        defer { ownWrites -= 1 }
        body()
    }
}
