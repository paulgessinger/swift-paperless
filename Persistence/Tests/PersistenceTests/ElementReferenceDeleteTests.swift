import Foundation
import GRDB
import SwiftUI
import Testing

@testable import DataModel
@testable import Persistence

@Suite("Deleting an element documents refer to")
struct ElementReferenceDeleteTests {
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
      try await database.replaceElements([tag(1), tag(2)], of: TagRecord.self, serverID: server)
      try await database.replaceElements(
        [1, 2].map {
          Correspondent(
            id: $0, name: "c\($0)", slug: "c\($0)", matchingAlgorithm: .none, match: "",
            isInsensitive: true)
        }, of: CorrespondentRecord.self, serverID: server)
      try await database.replaceElements(
        [1, 2].map {
          DocumentType(
            id: $0, name: "t\($0)", slug: "t\($0)", match: "", matchingAlgorithm: .none,
            isInsensitive: true)
        }, of: DocumentTypeRecord.self, serverID: server)
      try await database.replaceElements(
        [1, 2].map {
          StoragePath(
            id: $0, name: "p\($0)", path: "p", slug: "p\($0)", matchingAlgorithm: .none,
            match: "", isInsensitive: true)
        }, of: StoragePathRecord.self, serverID: server)
    }
  }

  private func tag(_ id: UInt) -> DataModel.Tag {
    DataModel.Tag(
      id: id, isInboxTag: false, name: "tag \(id)", slug: "tag-\(id)",
      color: Color(hex: "#3366cc")!.hex, match: "", matchingAlgorithm: .none,
      isInsensitive: true, parent: nil)
  }

  /// A document referring to element `element` of every kind, and to tag 9.
  private func document(_ id: UInt, element: UInt) -> DataModel.Document {
    DataModel.Document(
      id: id, title: "Doc \(id)", asn: id, documentType: element, correspondent: element,
      created: Date(timeIntervalSince1970: 1000), tags: [9, element],
      modified: Date(timeIntervalSince1970: 3000.123456), storagePath: element, owner: .user(1),
      notes: NotesPayload(count: 2),
      customFields: CustomFieldRawEntryList([CustomFieldRawEntry(field: 1, value: .integer(3))]))
  }

  private func without(_ reference: DocumentReference, _ document: DataModel.Document)
    -> DataModel.Document
  {
    var result = document
    switch reference {
    case .tag: result.tags = [9]
    case .correspondent: result.correspondent = nil
    case .documentType: result.documentType = nil
    case .storagePath: result.storagePath = nil
    }
    return result
  }

  private func elementExists(
    _ reference: DocumentReference, id: UInt, on server: UUID
  ) async throws -> Bool {
    switch reference {
    case .tag: try await database.element(TagRecord.self, serverID: server, id: id) != nil
    case .correspondent:
      try await database.element(CorrespondentRecord.self, serverID: server, id: id) != nil
    case .documentType:
      try await database.element(DocumentTypeRecord.self, serverID: server, id: id) != nil
    case .storagePath:
      try await database.element(StoragePathRecord.self, serverID: server, id: id) != nil
    }
  }

  @Test(
    "The element goes, and the reference to it in every document that had one",
    arguments: DocumentReference.allCases)
  func delete(_ reference: DocumentReference) async throws {
    let referring = [document(1, element: 1), document(2, element: 1)]
    let untouched = document(3, element: 2)
    try await database.upsertDocuments(referring + [untouched], serverID: server)

    try await database.deleteElement(reference, id: 1, serverID: server)

    let expected = referring.map { without(reference, $0) }
    for document in expected + [untouched] {
      #expect(try await database.document(serverID: server, id: document.id) == document)
    }
    #expect(try await elementExists(reference, id: 1, on: server) == false)
    #expect(try await elementExists(reference, id: 2, on: server))
    // The attribute columns and tables say what `data` says.
    #expect(
      try await database.documentIDsDiffering(
        from: (expected + [untouched]).map(DocumentAttributes.init), serverID: server) == [])
    let tagRows = try await database.writer.read {
      try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM document_tag WHERE tag_id = 1")
    }
    #expect(tagRows == (reference == .tag ? 0 : 2))
  }

  @Test(
    "Another server's documents and elements are left alone", arguments: DocumentReference.allCases)
  func otherServer(_ reference: DocumentReference) async throws {
    let document = document(1, element: 1)
    try await database.upsertDocuments([document], serverID: other)

    try await database.deleteElement(reference, id: 1, serverID: server)

    #expect(try await database.document(serverID: other, id: 1) == document)
    #expect(try await elementExists(reference, id: 1, on: other))
  }

  @Test("A failed document rewrite also undoes the delete", arguments: DocumentReference.allCases)
  func oneTransaction(_ reference: DocumentReference) async throws {
    let document = document(1, element: 1)
    try await database.upsertDocuments([document], serverID: server)
    try await database.writer.write { db in
      try db.execute(
        sql: """
          CREATE TRIGGER fail BEFORE UPDATE ON document
          BEGIN SELECT RAISE(ABORT, 'no'); END
          """)
    }

    await #expect(throws: (any Error).self) {
      try await database.deleteElement(reference, id: 1, serverID: server)
    }
    #expect(try await elementExists(reference, id: 1, on: server))
    #expect(try await database.document(serverID: server, id: 1) == document)
  }

  @Test("Lists aren't marked stale", arguments: DocumentReference.allCases)
  func placement(_ reference: DocumentReference) async throws {
    let key = QueryKey(sentinel: "test")
    try await database.replaceQueryPage(
      queryKey: key, serverID: server, documents: [document(1, element: 1)], totalCount: 1,
      basis: .initial)
    let generation = { [database] in
      try await database.writer.read {
        try Int.fetchAll(
          $0,
          sql: """
            SELECT order_generation FROM query_meta
            UNION ALL SELECT order_basis FROM query_meta
            """)
      }
    }
    let before = try await generation()

    try await database.deleteElement(reference, id: 1, serverID: server)

    #expect(
      try await database.document(serverID: server, id: 1)
        == without(reference, document(1, element: 1)))
    #expect(try await generation() == before)
  }
}
