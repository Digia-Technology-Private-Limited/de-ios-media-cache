import Foundation
import Testing
@testable import DigiaVideoEngine

/// Cross-stack parity: the Test Kit's `contracts/media-cache-key-vectors.json` must give the same keys
/// on every stack. Read from the workspace, never a copy, and fails when the file is not found.
@Suite("Media cache key vectors")
struct MediaCacheKeyVectorsTests {
    private struct Vectors: Decodable {
        struct Case: Decodable { let name: String; let input: String; let expected: String }
        let cases: [Case]
    }

    @Test func everyVectorGivesTheBackendKey() throws {
        let workspace = try #require(
            EngineTestkit.workspaceURL(), "testkit/contracts not found above \(#filePath)")
        let file = workspace.appendingPathComponent("testkit/contracts/media-cache-key-vectors.json")
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        #expect(!vectors.cases.isEmpty)
        for vector in vectors.cases {
            #expect(mediaCacheIdentity(of: vector.input) == vector.expected, "\(vector.name)")
        }
    }
}
