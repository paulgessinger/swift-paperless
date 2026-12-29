import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared
@testable import DataModel

/// A deleted element leaves the cached documents: at once when it is deleted
/// in the app, and at the next document sweep when the element sync finds it
/// gone.
@MainActor
@Suite
struct ElementDeleteTests {
  /// A document with tag and custom field `element`, and tag 9.
  private static func document(_ id: UInt, element: UInt) -> Document {
    Document(
      id: id, title: "document \(id)",
      created: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1000)),
      tags: [9, element], modified: Date(timeIntervalSince1970: 500.123456),
      owner: .user(StoreHarness.user.id),
      customFields: CustomFieldRawEntryList([
        CustomFieldRawEntry(field: element, value: .integer(3))
      ]))
  }

  /// `document` as the server leaves it after deleting tag 1.
  private static func withoutTag(_ document: Document) -> Document {
    var result = document
    result.tags.removeAll { $0 == 1 }
    return result
  }

  private static let documents = [
    document(1, element: 1), document(2, element: 1), document(3, element: 2),
  ]

  private static func tag(_ id: UInt) -> Tag { AppSharedTests.tag(id) }
  private static func customField(_ id: UInt) -> CustomField {
    CustomField(id: id, name: "f\(id)", dataType: .integer)
  }

  /// A harness whose server and cache hold tags and custom fields 1, 2 and 3
  /// and ``documents``: element 1 on two documents, 2 on one, 3 on none. The
  /// attribute comparison is not due.
  private static func harness() async throws -> StoreHarness {
    let harness = try await StoreHarness.make(documents: documents)
    let transient = harness.transient
    transient.addUser(StoreHarness.user)
    try transient.login(userId: StoreHarness.user.id)
    for id: UInt in [1, 2, 3] {
      _ = try await transient.update(tag: tag(id))
      _ = try await transient.update(customField: customField(id))
    }
    for document in documents {
      _ = try await transient.update(document: document)
    }
    try await harness.session.syncElements()
    try await harness.database.setDeltaWatermark(
      Date(timeIntervalSince1970: 1000), serverID: harness.serverID)
    try await harness.database.setAttributesComparedAt(Date(), serverID: harness.serverID)
    return harness
  }

  private static func cached(_ harness: StoreHarness) async throws -> [Document?] {
    var result: [Document?] = []
    for id: UInt in [1, 2, 3] {
      result.append(try await harness.database.document(serverID: harness.serverID, id: id))
    }
    return result
  }

  /// Counts the transient's attribute comparisons.
  private actor Comparisons {
    private(set) var count = 0
    func note(_ name: String) { if name == "documentSyncSnapshots" { count += 1 } }
  }

  private static func comparisons(_ harness: StoreHarness) -> Comparisons {
    let comparisons = Comparisons()
    harness.transient.onRequest = { name in await comparisons.note(name) }
    return comparisons
  }

  /// An element sync, then a document sweep.
  private static func sync(_ harness: StoreHarness) async throws {
    try await harness.session.syncElements()
    #expect(await harness.session.reconcileDocuments(force: true).isClean)
  }

  @Test("Deleting an element in the app takes it off the cached documents")
  func deletedInApp() async throws {
    let harness = try await Self.harness()
    let repository = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)
    let comparisons = Self.comparisons(harness)

    try await repository.delete(tag: Self.tag(1))
    try await repository.delete(customField: Self.customField(1))

    // `modified` included.
    var expected = Self.documents.map(Self.withoutTag)
    for index in expected.indices {
      expected[index].customFields.values.removeAll { $0.field == 1 }
    }
    #expect(try await Self.cached(harness) == expected)
    #expect(await comparisons.count == 0)
  }

  @Test("An element deleted on the server leaves the cached documents at the next sweep")
  func deletedOnServer() async throws {
    let harness = try await Self.harness()
    try await harness.transient.delete(tag: Self.tag(1))
    // The fake does not take a deleted element off its documents.
    for document in Self.documents {
      _ = try await harness.transient.update(document: Self.withoutTag(document))
    }
    let comparisons = Self.comparisons(harness)

    try await Self.sync(harness)

    #expect(try await Self.cached(harness) == Self.documents.map(Self.withoutTag))
    #expect(await comparisons.count == 1)

    // Nothing left to find on the next sync.
    try await Self.sync(harness)
    #expect(await comparisons.count == 1)
  }

  @Test("An element that became private stays on the cached documents")
  func madePrivate() async throws {
    let harness = try await Self.harness()
    // Gone from the list, still on the server's documents.
    try await harness.transient.delete(tag: Self.tag(1))
    let comparisons = Self.comparisons(harness)

    try await Self.sync(harness)

    #expect(try await Self.cached(harness) == Self.documents)
    #expect(await comparisons.count == 1)

    try await Self.sync(harness)
    #expect(await comparisons.count == 1)
  }

  @Test("An element made private and taken off one document stays on the others")
  func madePrivateAndRemovedFromOne() async throws {
    let harness = try await Self.harness()
    try await harness.transient.delete(tag: Self.tag(1))
    _ = try await harness.transient.update(document: Self.withoutTag(Self.documents[0]))

    try await Self.sync(harness)

    #expect(
      try await Self.cached(harness) == [
        Self.withoutTag(Self.documents[0]), Self.documents[1], Self.documents[2],
      ])
  }

  @Test("An element no cached document refers to does not bring the comparison forward")
  func unreferenced() async throws {
    let harness = try await Self.harness()
    try await harness.transient.delete(tag: Self.tag(3))
    let comparisons = Self.comparisons(harness)

    try await Self.sync(harness)

    #expect(try await Self.cached(harness) == Self.documents)
    #expect(await comparisons.count == 0)
  }
}
