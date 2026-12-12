import AVFoundation
import Foundation

/// Public port for observing and driving the audio session state of a `VideoPlayerPool`.
/// When omitted (`nil`), `VideoPlayerPool` drives `AVAudioSession.sharedInstance()` directly.
@MainActor
public protocol SoundSessionPort: AnyObject, Sendable {
    var isOtherAudioPlaying: Bool { get }
    func prepareAmbient()
    func activatePlayback()
    func deactivatePlayback()
}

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
/// Another app's audio already playing when a Digia video would become audible by itself: the
/// session is not touched (it stays `.ambient`, mixing), and the video plays muted (AV-03,
/// `VideoShowing` rule 10). Only the user's own unmute takes the session.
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
        /// Another app's audio plays now (music, a podcast, Safari), or the system asks secondary
        /// audio to be silent for it.
        var isOtherAudioPlaying: @MainActor () -> Bool = { false }

        static let system = Operations(
            current: {
                let session = AVAudioSession.sharedInstance()
                return Setting(category: session.category, mode: session.mode, options: session.categoryOptions)
            },
            apply: { setting in
                try? AVAudioSession.sharedInstance().setCategory(
                    setting.category, mode: setting.mode, options: setting.options)
            },
            activate: { try? AVAudioSession.sharedInstance().setActive(true) },
            isOtherAudioPlaying: {
                let session = AVAudioSession.sharedInstance()
                return session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint
            }
        )
    }

    /// What Digia sets while one of its videos is audible.
    private static let audible = Setting(category: .playback, mode: .default, options: [])

    var operations: Operations
    private let port: SoundSessionPort?
    private var prepared = false
    private var remembered: Setting?

    nonisolated init(operations: Operations = .system, port: SoundSessionPort? = nil) {
        self.operations = operations
        self.port = port
    }

    /// The pool's first borrow: moves a default session to `.ambient`. Later calls do nothing.
    func prepare() {
        guard !prepared else { return }
        prepared = true
        if let port {
            port.prepareAmbient()
            return
        }
        guard operations.current().category == .soloAmbient else { return }
        operations.apply(Setting(category: .ambient, mode: .default, options: []))
    }

    /// Another app's audio already plays: a Digia video that starts by itself (autoplay, a mount, a
    /// story page opened unmuted) must not take the session from it (AV-03). It plays muted instead.
    var isOtherAudioPlaying: Bool {
        if let port { return port.isOtherAudioPlaying }
        return operations.isOtherAudioPlaying()
    }

    /// `SoundOwner.onOwnerChanged`.
    func ownerChanged(hasOwner: Bool) {
        if let port {
            if hasOwner {
                port.activatePlayback()
            } else {
                port.deactivatePlayback()
            }
            return
        }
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
