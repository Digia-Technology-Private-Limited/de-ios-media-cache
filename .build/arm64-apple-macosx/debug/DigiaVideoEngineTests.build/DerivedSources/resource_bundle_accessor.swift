import Foundation

extension Foundation.Bundle {
    static nonisolated let module: Bundle = {
        let mainPath = Bundle.main.bundleURL.appendingPathComponent("DigiaVideoEngine_DigiaVideoEngineTests.bundle").path
        let buildPath = "/private/tmp/claude-501/-Users-ram-Digia-de-workspace/26a58165-29ab-4d9e-9119-766dcde2fd11/scratchpad/worktrees/mc-fix-write-failure-fd-leak/.build/arm64-apple-macosx/debug/DigiaVideoEngine_DigiaVideoEngineTests.bundle"

        let preferredBundle = Bundle(path: mainPath)

        guard let bundle = preferredBundle ?? Bundle(path: buildPath) else {
            // Users can write a function called fatalError themselves, we should be resilient against that.
            Swift.fatalError("could not load resource bundle: from \(mainPath) or \(buildPath)")
        }

        return bundle
    }()
}