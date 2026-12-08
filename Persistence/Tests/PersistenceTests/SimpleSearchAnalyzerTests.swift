import Foundation
import Testing

@testable import Persistence

/// ``SimpleSearchAnalyzer`` against what tantivy-py 0.26 makes of the same
/// strings (`scripts/generate_search_analyzer.py`).
@Suite("Simple search analyzer")
struct SimpleSearchAnalyzerTests {
  private struct Vector: Decodable {
    let input: String
    let terms: [String]
  }

  @Test("Matches tantivy's simple search analyzer")
  func vectors() throws {
    let url = try #require(
      Bundle.module.url(forResource: "simple_search_vectors", withExtension: "json"))
    let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
    #expect(vectors.count > 100)
    for vector in vectors {
      #expect(SimpleSearchAnalyzer.terms(vector.input) == vector.terms, "\(vector.input)")
    }
  }

  @Test("Offsets point at the source of each term")
  func offsets() {
    var ranges: [Range<Int>] = []
    SimpleSearchAnalyzer.forEachTerm(" Straße  ok") { _, range in ranges.append(range) }
    #expect(ranges == [1..<8, 10..<12])
  }
}
