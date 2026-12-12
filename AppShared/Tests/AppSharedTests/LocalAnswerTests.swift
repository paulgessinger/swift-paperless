import DataModel
import Foundation
import Persistence
import Testing

@testable import AppShared

/// The filter's result from the stored documents: observed through the
/// store, and compared with the server's as a fill pages that in.
@Suite("Local answer")
@MainActor
struct LocalAnswerTests {
  private func doc(_ id: UInt, correspondent: UInt? = nil, modified: Date? = nil) -> Document {
    Document(
      id: id, title: "d\(id)", correspondent: correspondent,
      created: Date(timeIntervalSinceReferenceDate: 1000), tags: [], modified: modified)
  }

  private func date(_ t: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: t) }

  @Test("The store observes a filter's result over its rows")
  func storeObserves() async throws {
    let harness = try await StoreHarness.make(
      documents: [doc(1, correspondent: 5), doc(2), doc(3, correspondent: 5)])
    var filter = FilterState.empty
    filter.correspondent = .anyOf(ids: [5])

    var iterator = harness.store.observeLocalDocuments(matching: filter, limit: 10)
      .makeAsyncIterator()
    guard case .answered(let result)? = try await iterator.next() else {
      Issue.record("expected a result")
      return
    }
    #expect(Set(result.documents.map(\.id)) == [1, 3])
    #expect(result.totalCount == 2)
  }

  @Test("A filter the device can't evaluate is reported as such")
  func storeDeclines() async throws {
    let harness = try await StoreHarness.make(documents: [doc(1)])
    var filter = FilterState.empty
    filter.searchText = "invoice"
    filter.searchMode = .titleContent

    var iterator = harness.store.observeLocalDocuments(matching: filter, limit: 10)
      .makeAsyncIterator()
    #expect(try await iterator.next() == .unsupported([.textSearch]))
  }

  @Test("Equal id sets match, whatever the order")
  func comparisonMatches() {
    var comparison = LocalAnswerComparison(
      answer: LocalQueryAnswer(
        matches: [.init(id: 1, modified: nil), .init(id: 2, modified: nil)],
        filters: ["correspondent"]))
    #expect(comparison.unmatched(in: [doc(2), doc(1)]).isEmpty)
    comparison.note(page: [doc(2), doc(1)], cachedModified: [:])

    let summary = comparison.summary
    #expect(summary.matches)
    #expect(summary.serverCount == 2)
    #expect(summary.localCount == 2)
  }

  @Test("A document only the server lists is explained by the cached row")
  func comparisonCauses() {
    var comparison = LocalAnswerComparison(
      answer: LocalQueryAnswer(
        matches: [.init(id: 1, modified: date(1)), .init(id: 9, modified: date(1))],
        filters: ["tags"]))
    let page = [
      doc(1, modified: date(1)), doc(2, modified: date(5)), doc(3, modified: date(5)),
      doc(4, modified: date(5)),
    ]
    #expect(comparison.unmatched(in: page) == [2, 3, 4])
    // 2 has no row, 3's row is older, 4's row is current.
    comparison.note(page: page, cachedModified: [3: date(1), 4: date(5)])
    // A document repeated on a later page counts once.
    comparison.note(page: [doc(2, modified: date(5))], cachedModified: [:])

    let summary = comparison.summary
    #expect(!summary.matches)
    #expect(summary.serverCount == 4)
    let causes: [LocalAnswerComparison.Cause: Int] = [.noRow: 1, .staleRow: 1, .unexplained: 1]
    #expect(summary.serverOnly == causes)
    #expect(summary.localOnly == 1)
    #expect(summary.filters == ["tags"])
  }
}
