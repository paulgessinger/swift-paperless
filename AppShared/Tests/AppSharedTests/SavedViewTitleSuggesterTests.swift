import DataModel
import Foundation
import Testing

@testable import AppShared

@Suite
struct SavedViewTitleSuggesterTests {
  private static func rules(_ change: (inout FilterState) -> Void) -> [FilterRule] {
    FilterState.default.with(change).rules(for: .tantivy)
  }

  private static func tag(_ id: UInt, _ name: String) -> Tag {
    var tag = AppSharedTests.tag(id)
    tag.name = name
    return tag
  }

  private static func suggester(savedViews: [SavedView] = []) -> SavedViewTitleSuggester {
    func byID<T: Identifiable>(_ elements: [T]) -> [UInt: T] where T.ID == UInt {
      Dictionary(uniqueKeysWithValues: elements.map { ($0.id, $0) })
    }
    return SavedViewTitleSuggester(
      documentTypes: byID([
        DocumentType(
          id: 1, name: "Invoice", slug: "", match: "", matchingAlgorithm: .none,
          isInsensitive: true)
      ]),
      correspondents: byID(
        ["Telekom", "Vodafone", "Acme"].enumerated().map { index, name in
          Correspondent(
            id: UInt(index + 1), name: name, slug: "", matchingAlgorithm: .none, match: "",
            isInsensitive: true)
        }),
      tags: byID([tag(1, "Tax"), tag(2, "Unpaid")]),
      storagePaths: byID([
        StoragePath(
          id: 1, name: "Cabinet", path: "", slug: "", matchingAlgorithm: .none, match: "",
          isInsensitive: true)
      ]),
      customFields: byID([
        CustomField(id: 1, name: "Amount", dataType: .monetary),
        CustomField(id: 2, name: "Due", dataType: .date),
      ]),
      users: byID([
        User(id: 1, isSuperUser: false, username: "me", groups: []),
        User(id: 2, isSuperUser: false, username: "alice", groups: []),
      ]),
      currentUserID: 1,
      savedViews: byID(savedViews))
  }

  private func title(
    savedViews: [SavedView] = [], _ change: (inout FilterState) -> Void
  ) -> String {
    Self.suggester(savedViews: savedViews).title(for: .default.with(change))
  }

  /// The title after `change` to the filter of `view`.
  private func title(
    from view: SavedView, others: [SavedView] = [], _ change: (inout FilterState) -> Void
  ) -> String {
    Self.suggester(savedViews: [view] + others)
      .title(for: FilterState(savedView: view).with(change))
  }

  // MARK: Specific parts

  @Test func typeAndCorrespondent() {
    #expect(
      title {
        $0.correspondent = .anyOf(ids: [1])
        $0.documentType = .anyOf(ids: [1])
      } == "Invoice · Telekom")
  }

  @Test func tagAndDate() {
    #expect(
      title {
        $0.tags = .allOf(include: [1], exclude: [])
        $0.date.created = .range(.previousYear)
      } == "Tax · Previous year")
  }

  @Test("Only the first two values are named, in the order they were picked")
  func severalValues() {
    #expect(title { $0.correspondent = .anyOf(ids: [1, 2]) } == "Telekom, Vodafone")
    #expect(title { $0.correspondent = .anyOf(ids: [2, 1, 3]) } == "Vodafone, Telekom +1")
    #expect(title { $0.tags = .anyOf(ids: [2, 1]) } == "Unpaid, Tax")
  }

  @Test func searchText() {
    #expect(title { $0.searchText = " Heizung " } == "\"Heizung\"")
    #expect(title { $0.searchText = "  " } == "")
  }

  @Test func atMostThreeParts() {
    #expect(
      title {
        $0.searchText = "Heizung"
        $0.date.created = .range(.today)
        $0.tags = .anyOf(ids: [1])
        $0.correspondent = .anyOf(ids: [1])
        $0.documentType = .anyOf(ids: [1])
      } == "Invoice · Telekom · Tax")
  }

  @Test func dates() {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let end = Date(timeIntervalSince1970: 1_720_000_000)
    let startText = start.formatted(date: .abbreviated, time: .omitted)
    let endText = end.formatted(date: .abbreviated, time: .omitted)

    #expect(
      title { $0.date.created = .between(start: start, end: end) } == "\(startText) – \(endText)")
    #expect(title { $0.date.created = .between(start: start, end: nil) } == "≥ \(startText)")
    #expect(title { $0.date.created = .between(start: nil, end: end) } == "≤ \(endText)")
    #expect(title { $0.date.created = .between(start: nil, end: nil) } == "")
    #expect(
      title {
        $0.date.added = .range(.within(num: -3, interval: .month))
        $0.date.modified = .range(.today)
      } == "Added: Within 3 months · Modified: Today")
  }

  // MARK: General parts

  @Test func generalParts() {
    #expect(
      title { $0.tags = .allOf(include: [], exclude: [1, 2]) } == "Exclude tag: Tax, Unpaid")
    #expect(
      title { $0.correspondent = .noneOf(ids: [1]) } == "Exclude correspondent: Telekom")
    #expect(title { $0.documentType = .notAssigned } == "Document type: Not assigned")
    #expect(title { $0.owner = .anyOf(ids: [1]) } == "My documents")
    #expect(title { $0.owner = .noneOf(ids: [1]) } == "Shared with me")
    #expect(title { $0.owner = .anyOf(ids: [2]) } == "Owner: alice")
    #expect(title { $0.storagePath = .anyOf(ids: [1]) } == "Cabinet")
    #expect(title { $0.asn = .greaterThan(1234) } == "ASN > 1234")
    #expect(title { $0.asn = .isNull } == "ASN: Is empty")
    #expect(title { $0.duplicates = .with } == "With duplicates")
    #expect(
      title {
        $0.customField = .op(
          .and,
          [
            .expr(1, .gt, .integer(5)), .expr(2, .exists, .string("true")),
            .expr(1, .lt, .integer(9)),
          ])
      } == "Amount, Due")
  }

  @Test("General parts give way to a specific one")
  func generalPartsAreAFallback() {
    #expect(
      title {
        $0.tags = .allOf(include: [1], exclude: [2])
        $0.owner = .anyOf(ids: [1])
      } == "Tax")
  }

  // MARK: Sorting

  @Test("Sorting is named only if it is the only change")
  func sorting() {
    let ascending = FilterState.Sorting(field: .title, order: .ascending)
    #expect(title { $0.sorting = ascending } == "Title ↑")
    #expect(
      title {
        $0.sorting = ascending
        $0.owner = .anyOf(ids: [1])
      } == "My documents")
    #expect(
      title {
        $0.sorting = ascending
        $0.tags = .anyOf(ids: [99])
      } == "")
  }

  // MARK: Derived from a saved view

  private let invoices = SavedView(
    id: 1, name: "Invoices", sortField: .created,
    filterRules: rules {
      $0.documentType = .anyOf(ids: [1])
      $0.tags = .allOf(include: [1], exclude: [])
    })

  @Test("Only what was added to the saved view follows its name")
  func derived() {
    #expect(
      title(from: invoices) { $0.tags = .allOf(include: [1, 2], exclude: []) }
        == "Invoices · Unpaid")
    #expect(
      title(from: invoices) { $0.owner = .anyOf(ids: [1]) } == "Invoices · My documents")
    #expect(
      title(from: invoices) { $0.sorting = .init(field: .title, order: .descending) }
        == "Invoices · Title ↓")
  }

  @Test("The saved view's name counts towards the three parts")
  func derivedLength() {
    #expect(
      title(from: invoices) {
        $0.correspondent = .anyOf(ids: [1])
        $0.tags = .allOf(include: [1, 2], exclude: [])
        $0.searchText = "Heizung"
      } == "Invoices · Telekom · Unpaid")
  }

  @Test("Removing a filter leaves nothing to add to the saved view's name")
  func derivedByRemoval() {
    #expect(title(from: invoices) { $0.tags = .any } == "")
  }

  @Test("A filter whose saved view is gone is described in full")
  func deletedSavedView() {
    #expect(
      title {
        $0.savedView = 99
        $0.documentType = .anyOf(ids: [1])
      } == "Invoice")
  }

  // MARK: Existing names

  @Test("Unused parts are added until the title is new")
  func existingNames() {
    let filter: (inout FilterState) -> Void = {
      $0.documentType = .anyOf(ids: [1])
      $0.owner = .anyOf(ids: [1])
      $0.duplicates = .with
    }
    let first = SavedView(id: 1, name: "Invoice")
    let second = SavedView(id: 2, name: "Invoice · My documents")
    let third = SavedView(id: 3, name: "Invoice · My documents · With duplicates")

    #expect(title(savedViews: [first], filter) == "Invoice · My documents")
    #expect(
      title(savedViews: [first, second], filter) == "Invoice · My documents · With duplicates")
    #expect(title(savedViews: [first, second, third], filter) == "")
  }

  // MARK: Nothing to name

  @Test func unknownIDs() {
    #expect(title { $0.correspondent = .anyOf(ids: [98, 99]) } == "")
    #expect(title { $0.correspondent = .anyOf(ids: [99, 1]) } == "Telekom +1")
    #expect(title { _ in } == "")
  }

  @Test("Titles stay within the server's limit for names")
  func maximumLength() {
    #expect(title { $0.searchText = String(repeating: "a", count: 200) }.count == 128)
  }
}
