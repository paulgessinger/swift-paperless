import Foundation
import GRDB
import SwiftUI
import Testing

@testable import DataModel
@testable import Persistence

@Suite("What cached documents hold of a deleted element", .timeLimit(.minutes(1)))
struct ElementReferenceTests {
  typealias Kind = DocumentElementReference

  static let kinds: [Kind] = [.tag, .correspondent, .documentType, .storagePath, .customField]

  private let server = UUID()
  private let other = UUID()
  private let database: Persistence.Database

  init() async throws {
    database = try Database.seeded(serverID: server)
    try database.upsertConnection(
      ConnectionRecord(
        id: other, url: URL(string: "https://other.example.com/api/")!,
        user: .init(id: 2, isSuperUser: false, username: "other")))
    for server in [server, other] {
      for kind in Self.kinds { try await replace(kind, with: [1, 2], on: server) }
      try await database.upsertDocuments(
        [document(1, element: 1), document(2, element: 1), document(3, element: 2)],
        serverID: server)
    }
  }

  /// Replaces the elements of `kind` with ones of these ids, as a sync does.
  private func replace(_ kind: Kind, with ids: [UInt], on server: UUID) async throws {
    switch kind {
    case .tag:
      try await database.replaceElements(
        ids.map {
          DataModel.Tag(
            id: $0, isInboxTag: false, name: "tag \($0)", slug: "tag-\($0)",
            color: Color(hex: "#3366cc")!.hex, match: "", matchingAlgorithm: .none,
            isInsensitive: true, parent: nil)
        }, of: TagRecord.self, serverID: server)
    case .correspondent:
      try await database.replaceElements(
        ids.map {
          Correspondent(
            id: $0, name: "c\($0)", slug: "c\($0)", matchingAlgorithm: .none, match: "",
            isInsensitive: true)
        }, of: CorrespondentRecord.self, serverID: server)
    case .documentType:
      try await database.replaceElements(
        ids.map {
          DocumentType(
            id: $0, name: "t\($0)", slug: "t\($0)", match: "", matchingAlgorithm: .none,
            isInsensitive: true)
        }, of: DocumentTypeRecord.self, serverID: server)
    case .storagePath:
      try await database.replaceElements(
        ids.map {
          StoragePath(
            id: $0, name: "p\($0)", path: "p", slug: "p\($0)", matchingAlgorithm: .none,
            match: "", isInsensitive: true)
        }, of: StoragePathRecord.self, serverID: server)
    case .customField:
      try await database.replaceElements(
        ids.map { CustomField(id: $0, name: "f\($0)", dataType: .integer) },
        of: CustomFieldRecord.self, serverID: server)
    }
  }

  private func delete(_ kind: Kind, id: UInt, on server: UUID) async throws {
    switch kind {
    case .tag: try await database.deleteElement(TagRecord.self, serverID: server, id: id)
    case .correspondent:
      try await database.deleteElement(CorrespondentRecord.self, serverID: server, id: id)
    case .documentType:
      try await database.deleteElement(DocumentTypeRecord.self, serverID: server, id: id)
    case .storagePath:
      try await database.deleteElement(StoragePathRecord.self, serverID: server, id: id)
    case .customField: try await database.deleteCustomField(id: id, serverID: server)
    }
  }

  private func elementIDs(_ kind: Kind, on server: UUID) async throws -> [UInt] {
    switch kind {
    case .tag: try await database.elements(TagRecord.self, serverID: server).map(\.id)
    case .correspondent:
      try await database.elements(CorrespondentRecord.self, serverID: server).map(\.id)
    case .documentType:
      try await database.elements(DocumentTypeRecord.self, serverID: server).map(\.id)
    case .storagePath:
      try await database.elements(StoragePathRecord.self, serverID: server).map(\.id)
    case .customField:
      try await database.elements(CustomFieldRecord.self, serverID: server).map(\.id)
    }
  }

  /// A document referring to element `element` of every kind, and to tag and
  /// custom field 9.
  private func document(_ id: UInt, element: UInt) -> DataModel.Document {
    DataModel.Document(
      id: id, title: "Doc \(id)", asn: id, documentType: element, correspondent: element,
      created: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1000)),
      tags: [9, element], modified: Date(timeIntervalSince1970: 3000.123456),
      storagePath: element, owner: .user(1), notes: NotesPayload(count: 2),
      customFields: CustomFieldRawEntryList([
        CustomFieldRawEntry(field: element, value: .integer(3)),
        CustomFieldRawEntry(field: 9, value: .string("kept")),
      ]))
  }

  /// `document` as the server leaves it after deleting element 1 of `kind`.
  private func without(_ kind: Kind, _ document: DataModel.Document) -> DataModel.Document {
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

  private func cached(_ id: UInt, on server: UUID) async throws -> DataModel.Document? {
    try await database.document(serverID: server, id: id)
  }

  /// The cached documents are as written, but for element 1 of `kind` on
  /// `stripped`.
  private func expectDocuments(strippedOf kind: Kind?, on stripped: UUID?) async throws {
    for server in [server, other] {
      for (id, element) in [(1, 1), (2, 1), (3, 2)] as [(UInt, UInt)] {
        var expected = document(id, element: element)
        if let kind, server == stripped { expected = without(kind, expected) }
        #expect(try await cached(id, on: server) == expected)
      }
    }
  }

  @Test("Deleting an element takes it off the cached documents", arguments: kinds)
  func delete(_ kind: Kind) async throws {
    try await delete(kind, id: 1, on: server)

    #expect(try await elementIDs(kind, on: server) == [2])
    #expect(try await elementIDs(kind, on: other) == [1, 2])
    // `modified` and every other value included.
    try await expectDocuments(strippedOf: kind, on: server)
  }

  @Test(
    "An element gone from the list while a document refers to it makes the comparison due",
    arguments: kinds)
  func vanished(_ kind: Kind) async throws {
    let compared = Date(timeIntervalSinceReferenceDate: 1000)
    for server in [server, other] {
      try await database.setAttributesComparedAt(compared, serverID: server)
    }

    // Element 3 is on no document.
    try await replace(kind, with: [1, 2, 3], on: server)
    try await replace(kind, with: [1, 2], on: server)
    #expect(try await database.attributesComparedAt(serverID: server) == compared)

    try await replace(kind, with: [2], on: server)

    #expect(try await database.attributesComparedAt(serverID: server) == nil)
    #expect(try await database.attributesComparedAt(serverID: other) == compared)
    // The documents keep the reference: the element may only be hidden.
    try await expectDocuments(strippedOf: nil, on: nil)

    // Once: the element is gone from the table.
    try await database.setAttributesComparedAt(compared, serverID: server)
    try await replace(kind, with: [2], on: server)
    #expect(try await database.attributesComparedAt(serverID: server) == compared)
  }

  @Test("Open observations of a document and of a list repaint", arguments: kinds)
  func observations(_ kind: Kind) async throws {
    let key = QueryKey(sentinel: "q")
    try await database.replaceQueryPage(
      queryKey: key, serverID: server, documents: [document(1, element: 1)], totalCount: 1,
      basis: .initial)
    var single = database.observeDocument(serverID: server, id: 1).makeAsyncIterator()
    var list = database.observeDocumentPrefix(queryKey: key, serverID: server, limit: 10)
      .makeAsyncIterator()
    // The initial values: both observations are subscribed.
    #expect(try await single.next() == document(1, element: 1))
    #expect(try await list.next()?.count == 1)

    try await delete(kind, id: 1, on: server)

    let expected = without(kind, document(1, element: 1))
    #expect(try await single.next() == expected)
    #expect(try await list.next() == [.loaded(expected)])
  }
}
