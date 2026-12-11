import AVFoundation
import Foundation

/// The shared `AVAudioSession`, driven by who owns the sound (`SoundOwner`), so Digia takes audio
/// from other apps only while one of its videos is audible. The pool owns one.
///
/// - First borrow: a session still at the system default (`.soloAmbient`, the host never chose)
///   becomes `.ambient`, so Digia videos that are muted mix with other apps' audio and follow the
///   Silent switch. A category the host chose is left alone.
/// - The sound gets an owner and the session is `.ambient` or `.soloAmbient` (the default, or what
///   Digia set): that setting is remembered and the session becomes `.playback`, active, so the
///   audible video plays whatever the Silent switch says. Any other category is the host's own
///   choice of how its app plays sound (`.playback`, `.playAndRecord`, `.multiRoute`, `.record`):
///   nothing is changed or remembered.
/// - The sound has no owner: the remembered setting is put back, but only while the session is still
///   what Digia set. If the host changed it meanwhile, it is left as the host has it.
///
/// An interruption (another app, a call) pauses the `AVPlayer`; its showing mutes it, lets the
/// sound go (which comes back here, so the session mixes again) and plays it on muted (#2). Every session call is best effort: a failure changes nothing
/// else. Main thread only.
@MainActor
final class SoundSession {
    struct Setting: Equatable {
        var category: AVAudioSession.Category
        var mode: AVAudioSession.Mode
        var options: AVAudioSession.CategoryOptions
    }

    /// The three things the session does, so the transitions run in a test without a real session.
    struct Operations {
        var current: @MainActor () -> Setting
        var apply: @MainActor (Setting) -> Void
        var activate: @MainActor () -> Void

        static let system = Operations(
            current: {
                let session = AVAudioSession.sharedInstance()
                return Setting(category: session.category, mode: session.mode, options: session.categoryOptions)
            },
            apply: { setting in
                try? AVAudioSession.sharedInstance().setCategory(
                    setting.category, mode: setting.mode, options: setting.options)
            },
            activate: { try? AVAudioSession.sharedInstance().setActive(true) }
        )
    }

    /// What Digia sets while one of its videos is audible.
    private static let audible = Setting(category: .playback, mode: .default, options: [])

    var operations: Operations
    private var prepared = false
    private var remembered: Setting?

    nonisolated init(operations: Operations = .system) {
        self.operations = operations
    }

    /// The pool's first borrow: moves a default session to `.ambient`. Later calls do nothing.
    func prepare() {
        guard !prepared else { return }
        prepared = true
        guard operations.current().category == .soloAmbient else { return }
        operations.apply(Setting(category: .ambient, mode: .default, options: []))
    }

    /// `SoundOwner.onOwnerChanged`.
    func ownerChanged(hasOwner: Bool) {
        if hasOwner {
            let current = operations.current()
            guard current.category == .ambient || current.category == .soloAmbient else { return }
            remembered = current
            operations.apply(Self.audible)
            operations.activate()
        } else if let previous = remembered {
            remembered = nil
            if operations.current() == Self.audible { operations.apply(previous) }
        }
    }
}
