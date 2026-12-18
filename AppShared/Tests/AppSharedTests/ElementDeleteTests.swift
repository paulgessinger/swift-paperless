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
  enum Kind: CaseIterable {
    case tag, correspondent, documentType, storagePath, customField
  }

  /// A document referring to element `element` of every kind, and to tag 9.
  private static func document(_ id: UInt, element: UInt) -> Document {
    Document(
      id: id, title: "document \(id)", documentType: element, correspondent: element,
      created: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1000)),
      tags: [9, element], modified: Date(timeIntervalSince1970: 500.123456),
      storagePath: element, owner: .user(StoreHarness.user.id),
      customFields: CustomFieldRawEntryList([
        CustomFieldRawEntry(field: element, value: .integer(3))
      ]))
  }

  /// `document` as the server leaves it after deleting element 1 of `kind`.
  private static func without(_ kind: Kind, _ document: Document) -> Document {
    var result = document
    switch kind {
    case .tag: result.tags.removeAll { $0 == 1 }
    case .correspondent: if result.correspondent == 1 { result.correspondent = nil }
    case .documentType: if result.documentType == 1 { result.documentType = nil }
    case .storagePath: if result.storagePath == 1 { result.storagePath = nil }
    case .customField: result.customFields.values.removeAll { $0.field == 1 }
    }
    return result
  }

  private static let documents = [
    document(1, element: 1), document(2, element: 1), document(3, element: 2),
  ]

  private static func tag(_ id: UInt) -> Tag { AppSharedTests.tag(id) }
  private static func correspondent(_ id: UInt) -> Correspondent {
    Correspondent(
      id: id, name: "c\(id)", slug: "c\(id)", matchingAlgorithm: .none, match: "",
      isInsensitive: true)
  }
  private static func documentType(_ id: UInt) -> DocumentType {
    DocumentType(
      id: id, name: "t\(id)", slug: "t\(id)", match: "", matchingAlgorithm: .none,
      isInsensitive: true)
  }
  private static func storagePath(_ id: UInt) -> StoragePath {
    StoragePath(
      id: id, name: "p\(id)", path: "p", slug: "p\(id)", matchingAlgorithm: .none, match: "",
      isInsensitive: true)
  }
  private static func customField(_ id: UInt) -> CustomField {
    CustomField(id: id, name: "f\(id)", dataType: .integer)
  }

  /// A harness whose server and cache hold elements 1, 2 and 3 of every kind
  /// and ``documents``: element 1 on two documents, 2 on one, 3 on none.
  private static func harness() async throws -> StoreHarness {
    let harness = try await StoreHarness.make(documents: documents)
    let transient = harness.transient
    transient.addUser(StoreHarness.user)
    try transient.login(userId: StoreHarness.user.id)
    for id: UInt in [1, 2, 3] {
      _ = try await transient.update(tag: tag(id))
      _ = try await transient.update(correspondent: correspondent(id))
      _ = try await transient.update(documentType: documentType(id))
      _ = try await transient.update(storagePath: storagePath(id))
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

  /// Deletes element `id` of `kind` through `repository`.
  private static func delete(
    _ kind: Kind, id: UInt, from repository: some Repository
  ) async throws {
    switch kind {
    case .tag: try await repository.delete(tag: tag(id))
    case .correspondent: try await repository.delete(correspondent: correspondent(id))
    case .documentType: try await repository.delete(documentType: documentType(id))
    case .storagePath: try await repository.delete(storagePath: storagePath(id))
    case .customField: try await repository.delete(customField: customField(id))
    }
  }

  private static func cached(_ harness: StoreHarness) async throws -> [Document?] {
    var result: [Document?] = []
    for id: UInt in [1, 2, 3] {
      result.append(try await harness.database.document(serverID: harness.serverID, id: id))
    }
    return result
  }

  /// Counts the transient's requests of one name.
  private actor Requests {
    let name: String
    private(set) var count = 0
    init(_ name: String) { self.name = name }
    func note(_ name: String) { if name == self.name { count += 1 } }
  }

  private static func requests(_ name: String, _ harness: StoreHarness) -> Requests {
    let requests = Requests(name)
    harness.transient.onRequest = { name in await requests.note(name) }
    return requests
  }

  /// An element sync, then a document sweep.
  private static func sync(_ harness: StoreHarness) async throws {
    try await harness.session.syncElements()
    #expect(await harness.session.reconcileDocuments(force: true).isClean)
  }

  @Test(
    "Deleting an element in the app takes it off the cached documents",
    arguments: Kind.allCases)
  func deletedInApp(_ kind: Kind) async throws {
    let harness = try await Self.harness()
    let repository = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)
    let fetches = Self.requests("documentsByID", harness)

    try await Self.delete(kind, id: 1, from: repository)

    // `modified` included.
    #expect(try await Self.cached(harness) == Self.documents.map { Self.without(kind, $0) })
    #expect(await fetches.count == 0)
  }

  @Test(
    "An element deleted on the server leaves the cached documents at the next sweep",
    arguments: Kind.allCases)
  func deletedOnServer(_ kind: Kind) async throws {
    let harness = try await Self.harness()
    try await Self.delete(kind, id: 1, from: harness.transient)
    // The fake does not take a deleted element off its documents.
    for document in Self.documents {
      _ = try await harness.transient.update(document: Self.without(kind, document))
    }
    let comparisons = Self.requests("documentAttributes", harness)

    try await Self.sync(harness)

    #expect(try await Self.cached(harness) == Self.documents.map { Self.without(kind, $0) })
    #expect(await comparisons.count == 1)

    // Nothing left to find on the next sync.
    try await Self.sync(harness)
    #expect(await comparisons.count == 1)
  }

  @Test(
    "An element that became private stays on the cached documents",
    arguments: Kind.allCases)
  func madePrivate(_ kind: Kind) async throws {
    let harness = try await Self.harness()
    // Gone from the list, still on the server's documents.
    try await Self.delete(kind, id: 1, from: harness.transient)
    let comparisons = Self.requests("documentAttributes", harness)

    try await Self.sync(harness)

    #expect(try await Self.cached(harness) == Self.documents)
    #expect(await comparisons.count == 1)

    try await Self.sync(harness)
    #expect(await comparisons.count == 1)
  }

  @Test(
    "An element no cached document refers to does not bring the comparison forward",
    arguments: Kind.allCases)
  func unreferenced(_ kind: Kind) async throws {
    let harness = try await Self.harness()
    try await Self.delete(kind, id: 3, from: harness.transient)
    let comparisons = Self.requests("documentAttributes", harness)

    try await Self.sync(harness)

    #expect(try await Self.cached(harness) == Self.documents)
    #expect(await comparisons.count == 0)
  }
}
