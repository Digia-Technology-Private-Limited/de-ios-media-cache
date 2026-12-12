import Foundation

/// Something that can hold playback focus (`VideoPlayerPool.playback`).
@MainActor
public protocol PlaybackClaimant: AnyObject {
    /// The player this claimant plays, so a claimant sharing it (a rail card and the story page that
    /// took its player over) is never paused by the other's claim.
    var playbackPlayer: DigiaVideoPlayer? { get }
    /// A later claimant took the focus: this one pauses until `playbackResumed`.
    func playbackPreempted(by newOwner: PlaybackClaimant)
    /// The claimant above this one let go: it is on top again. False when it cannot play any more,
    /// so the focus goes on to the next claimant below.
    func playbackResumed() -> Bool
}

/// Which Digia video plays (Scenario 3B): the latest to start playing does, and the ones it
/// preempted pause, kept on a LIFO stack. When the top lets go (closes, pauses, fails, ends) the
/// claimant below resumes. Claimants are held weakly and compared by identity. Main thread only.
@MainActor
public final class PlaybackOwner {
    private struct Entry { weak var claimant: PlaybackClaimant? }
    private var stack: [Entry] = []

    public nonisolated init() {}

    /// The claimant that plays now, if any.
    public var currentOwner: PlaybackClaimant? {
        prune()
        return stack.last?.claimant
    }

    /// Whether `claimant` is on the stack, playing or preempted.
    public func contains(_ claimant: PlaybackClaimant) -> Bool {
        prune()
        return stack.contains { $0.claimant === claimant }
    }

    /// Whether a claimant other than `claimant` on the stack plays `player` (a rail card and the
    /// story page that took its player over).
    func isShared(_ player: DigiaVideoPlayer, besides claimant: PlaybackClaimant) -> Bool {
        prune()
        return stack.contains { $0.claimant !== claimant && $0.claimant?.playbackPlayer === player }
    }

    /// `claimant` starts playing: it goes on top, and the previous top pauses, unless it plays the
    /// very same player.
    public func claim(_ claimant: PlaybackClaimant) {
        prune()
        if stack.last?.claimant === claimant { return }
        let previous = stack.last?.claimant
        stack.removeAll { $0.claimant === claimant }
        stack.append(Entry(claimant: claimant))
        guard let previous else { return }
        if let mine = claimant.playbackPlayer, mine === previous.playbackPlayer {
            VideoEngineDebug.log("playback handed over on the same player")
            return
        }
        VideoEngineDebug.log("playback taken: the previous video pauses")
        // Every claimant below that plays the previous one's player pauses with it (a rail card
        // whose player a story page took over, then a later page took the playback): each is
        // preempted, so it resumes when it is on top again instead of taking the pause for its own.
        if let paused = previous.playbackPlayer {
            let sharing = stack.compactMap(\.claimant).filter {
                $0 !== previous && $0 !== claimant && $0.playbackPlayer === paused
            }
            for other in sharing { other.playbackPreempted(by: claimant) }
        }
        previous.playbackPreempted(by: claimant)
    }

    /// `claimant` stops playing or leaves. When it was on top, the claimant below resumes.
    public func release(_ claimant: PlaybackClaimant) {
        prune()
        guard let index = stack.firstIndex(where: { $0.claimant === claimant }) else { return }
        let wasTop = index == stack.count - 1
        stack.remove(at: index)
        guard wasTop else { return }
        resumeTop()
    }

    /// The pool is torn down: nobody plays.
    func releaseAll() {
        stack.removeAll()
    }

    private func resumeTop() {
        while let top = stack.last?.claimant {
            if top.playbackResumed() {
                VideoEngineDebug.log("playback returned to the video below")
                return
            }
            stack.removeLast()
            prune()
        }
    }

    private func prune() {
        stack.removeAll { $0.claimant == nil }
    }
}
