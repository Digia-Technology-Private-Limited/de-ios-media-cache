import Foundation
import Testing
@testable import DigiaVideoEngine

/// Cross-stack parity: the backend's vector file must give the same keys on every stack.
@Suite("Media cache key vectors")
struct MediaCacheKeyVectorsTests {
    private struct Vectors: Decodable {
        struct Case: Decodable { let name: String; let input: String; let expected: String }
        let cases: [Case]
    }

    @Test func everyVectorGivesTheBackendKey() throws {
        let file = try #require(Bundle.module.url(
            forResource: "media-cache-key-vectors.json", withExtension: nil, subdirectory: "media"))
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        #expect(!vectors.cases.isEmpty)
        for vector in vectors.cases {
            #expect(mediaCacheIdentity(of: vector.input) == vector.expected, "\(vector.name)")
        }
    }
}
