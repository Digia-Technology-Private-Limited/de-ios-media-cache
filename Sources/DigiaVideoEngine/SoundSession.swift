import AVFoundation
import Foundation

/// The shared `AVAudioSession`, driven by who owns the sound (`SoundOwner`), so Digia takes audio
/// from other apps only while one of its videos is audible. The pool owns one.
///
/// - First borrow: a session still at the system default (`.soloAmbient`, the host never chose)
///   becomes `.ambient`, so Digia videos that are muted mix with other apps' audio and follow the
///   Silent switch. A category the host chose is left alone.
/// - The sound gets an owner: the category in force is remembered (once) and the session becomes
///   `.playback`, active, so the audible video plays whatever the Silent switch says.
/// - The sound has no owner: the remembered category, mode and options are put back.
///
/// An interruption (another app, a call) pauses the `AVPlayer`, which ends its showing's
/// ownership, which comes back here. Every session call is best effort: a failure changes nothing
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
            if remembered == nil { remembered = operations.current() }
            operations.apply(Setting(category: .playback, mode: .default, options: []))
            operations.activate()
        } else if let previous = remembered {
            remembered = nil
            operations.apply(previous)
        }
    }
}
