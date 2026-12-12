import DataModel
import Foundation
import Persistence
import Testing

@testable import AppShared

/// The filter's result from the stored documents, observed through the store.
@Suite("Local answer")
@MainActor
struct LocalAnswerTests {
  private func doc(_ id: UInt, correspondent: UInt? = nil) -> Document {
    Document(
      id: id, title: "d\(id)", correspondent: correspondent,
      created: Date(timeIntervalSinceReferenceDate: 1000), tags: [])
  }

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
    // A search of the texts needs every document's text indexed; none is here.
    filter.searchMode = .titleContent

    var iterator = harness.store.observeLocalDocuments(matching: filter, limit: 10)
      .makeAsyncIterator()
    #expect(try await iterator.next() == .unsupported([.textSearch]))
  }
}
