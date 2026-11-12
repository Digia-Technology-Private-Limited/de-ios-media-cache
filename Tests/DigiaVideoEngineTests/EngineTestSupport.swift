import Foundation
import Testing

extension Tag {
    @Tag static var media: Self
    @Tag static var unit: Self
    @Tag static var inline: Self
}

/// Finds the de_workspace checkout this repo sits in, for the Test Kit's shared files: the first
/// folder above this file that holds `testkit/contracts`.
enum EngineTestkit {
    static func workspaceURL(file: StaticString = #filePath) -> URL? {
        var current = URL(fileURLWithPath: "\(file)").deletingLastPathComponent()
        for _ in 0..<12 {
            if FileManager.default.fileExists(atPath: current.appendingPathComponent("testkit/contracts").path) {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }
}

/// Whether the Test Kit is cloned around this repo. Use as `.enabled(if: testkitAvailable, ...)`.
let testkitAvailable = EngineTestkit.workspaceURL() != nil
let testkitSkipReason: Comment = "Test Kit not found around this repo; clone it inside de_workspace"

/// Turns the main run loop until `condition` holds or `timeout` passes; answers whether it held.
@MainActor
func waitUntilEngine(timeout: TimeInterval = 10.0, condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        drainMainRunLoop(for: 0.02)
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

/// Runs main-queue work scheduled meanwhile (the pool's posts, timers).
@MainActor
private func drainMainRunLoop(for seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}
