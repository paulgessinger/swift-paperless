import Foundation
import GRDB
import Testing

@testable import DataModel
@testable import Persistence

@Suite("Comparing document attributes against cached rows")
struct DocumentAttributeComparisonTests {
  private let server = UUID()
  private let other = UUID()
  private let database: Persistence.Database

  init() throws {
    database = try Database.seeded(serverID: server)
    try database.upsertConnection(
      ConnectionRecord(
        id: other, url: URL(string: "https://other.example.com/api/")!,
        user: .init(id: 2, isSuperUser: false, username: "other")))
  }

  private func entry(_ field: UInt, _ value: CustomFieldRawValue) -> CustomFieldRawEntry {
    CustomFieldRawEntry(field: field, value: value)
  }

  /// One custom field of every kind of value a row can hold.
  private var everyValue: [CustomFieldRawEntry] {
    [
      entry(1, .string("line one\nline two \"quoted\" 🎉")),
      entry(2, .string("2024-05-06")),
      entry(3, .boolean(true)),
      entry(4, .boolean(false)),
      entry(5, .integer(42)),
      entry(6, .float(3.0)),
      entry(7, .float(0.1)),
      entry(8, .float(123456789.125)),
      entry(9, .float(1e-7)),
      entry(10, .float(1e21)),
      entry(11, .string("EUR12.50")),
      entry(12, .idList([2, 5])),
      entry(13, .idList([])),
      entry(14, .none),
    ]
  }

  private func document(
    _ id: UInt, owner: Owner = .user(3), tags: [UInt] = [7, 1, 2],
    fields: [CustomFieldRawEntry]? = nil
  ) -> Document {
    Document(
      id: id, title: "Doc \(id)", asn: id, documentType: 4, correspondent: 5,
      created: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1000)), tags: tags,
      modified: Date(timeIntervalSince1970: 1_781_267_225.988671), storagePath: 6, owner: owner,
      customFields: CustomFieldRawEntryList(fields ?? everyValue))
  }

  private func differing(_ attributes: [DocumentSyncSnapshot]) async throws -> [UInt] {
    try await database.documentIDsDiffering(from: attributes, serverID: server).sorted()
  }

  /// Overwrites the stored JSON of one custom field value.
  private func store(_ json: String, document: UInt, field: UInt) async throws {
    try await database.writer.write { [server] db in
      try db.execute(
        sql: """
          UPDATE document_custom_field SET value = ?
          WHERE server_id = ? AND document_id = ? AND field_id = ?
          """,
        arguments: [json, server, document, field])
    }
  }

  @Test("The attributes of the documents as they were written do not differ")
  func unchanged() async throws {
    let documents = [
      document(1), document(2, owner: .unset), document(3, owner: .none),
      document(4, tags: [], fields: []),
    ]
    try await database.upsertDocuments(documents, serverID: server)

    #expect(try await differing(documents.map(DocumentSyncSnapshot.init)) == [])
  }

  @Test("The order of tags and of custom fields makes no difference")
  func order() async throws {
    try await database.upsertDocuments([document(1)], serverID: server)
    var reordered = DocumentSyncSnapshot(document(1))
    reordered.tags = [2, 7, 1]
    reordered.customFields.values.reverse()

    #expect(try await differing([reordered]) == [])
  }

  @Test("No owner and an unset owner are the same")
  func owner() async throws {
    try await database.upsertDocuments(
      [document(1, owner: .unset), document(2, owner: .none)], serverID: server)
    var none = DocumentSyncSnapshot(document(1))
    none.owner = .none
    var unset = DocumentSyncSnapshot(document(2))
    unset.owner = .unset

    #expect(try await differing([none, unset]) == [])
  }

  @Test("A value stored in another spelling of the same value does not differ")
  func spelling() async throws {
    try await database.upsertDocuments([document(1)], serverID: server)
    try await store("3.0", document: 1, field: 6)
    try await store("[2, 5]", document: 1, field: 12)

    #expect(try await differing([DocumentSyncSnapshot(document(1))]) == [])
  }

  @Test("A document read back from its row does not differ from it")
  func roundTrip() async throws {
    try await database.upsertDocuments([document(1), document(2, owner: .unset)], serverID: server)
    var stored: [Document] = []
    for id: UInt in [1, 2] {
      stored.append(try #require(try await database.document(serverID: server, id: id)))
    }

    #expect(try await differing(stored.map(DocumentSyncSnapshot.init)) == [])
  }

  @Test(
    "A changed attribute differs",
    arguments: [
      "modified", "correspondent", "documentType", "storagePath", "owner", "ownerRemoved",
      "tagRemoved", "tagAdded", "fieldRemoved", "fieldAdded", "fieldValue", "fieldCleared",
      "fieldType",
    ])
  func changed(_ what: String) async throws {
    try await database.upsertDocuments([document(1), document(2)], serverID: server)
    var attributes = DocumentSyncSnapshot(document(1))
    switch what {
    case "modified": attributes.modified = attributes.modified?.addingTimeInterval(0.001)
    case "correspondent": attributes.correspondent = nil
    case "documentType": attributes.documentType = 9
    case "storagePath": attributes.storagePath = nil
    case "owner": attributes.owner = .user(4)
    case "ownerRemoved": attributes.owner = .unset
    case "tagRemoved": attributes.tags = [7, 1]
    case "tagAdded": attributes.tags.append(9)
    case "fieldRemoved": attributes.customFields.values.removeFirst()
    case "fieldAdded": attributes.customFields.values.append(entry(99, .integer(1)))
    case "fieldValue": attributes.customFields.values[4].value = .integer(43)
    case "fieldCleared": attributes.customFields.values[0].value = .none
    case "fieldType": attributes.customFields.values[4].value = .string("42")
    default: Issue.record("unknown case \(what)")
    }

    #expect(try await differing([attributes, DocumentSyncSnapshot(document(2))]) == [1])
  }

  @Test(
    "A custom field value the app cannot represent is not compared, the rest of the document is",
    arguments: ["listed", "stored", "storedInvalid"])
  func unknownValue(_ side: String) async throws {
    try await database.upsertDocuments([document(1), document(2)], serverID: server)
    var attributes = [DocumentSyncSnapshot(document(1)), DocumentSyncSnapshot(document(2))]
    switch side {
    case "listed":
      attributes[0].customFields.values[4].value = .unknown
      attributes[1].customFields.values[4].value = .unknown
    case "stored":
      try await store(#"{"amount": 1}"#, document: 1, field: 5)
      try await store(#"{"amount": 1}"#, document: 2, field: 5)
    case "storedInvalid":
      try await store("not json", document: 1, field: 5)
      try await store("not json", document: 2, field: 5)
    default: Issue.record("unknown case \(side)")
    }
    #expect(try await differing(attributes) == [])

    attributes[0].tags = [7, 1]
    attributes[1].customFields.values[0].value = .string("changed")
    #expect(try await differing(attributes) == [1, 2])
  }

  @Test("Documents without a row on this server are left out")
  func withoutRow() async throws {
    try await database.upsertDocuments([document(1)], serverID: server)
    try await database.upsertDocuments([document(2, tags: [1])], serverID: other)

    #expect(
      try await differing([DocumentSyncSnapshot(document(1)), DocumentSyncSnapshot(document(2))])
        == [])
  }

  @Test("More documents than one slice takes")
  func manyDocuments() async throws {
    let documents = (1...2200).map { document(UInt($0), fields: [entry(1, .integer($0))]) }
    try await database.upsertDocuments(documents, serverID: server)
    var attributes = documents.map(DocumentSyncSnapshot.init)
    attributes[0].tags = []
    attributes[1700].correspondent = nil
    attributes[2199].customFields.values[0].value = .integer(0)

    #expect(try await differing(attributes) == [1, 1701, 2200])
  }

  @Test("The comparison stops when its task is cancelled")
  func cancellation() async throws {
    try await database.upsertDocuments([document(1)], serverID: server)
    let attributes = [DocumentSyncSnapshot(document(1))]
    let task = Task { [database, server] in
      await Task.yield()
      while !Task.isCancelled { await Task.yield() }
      return try await database.documentIDsDiffering(from: attributes, serverID: server)
    }
    task.cancel()

    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test("The time of the last comparison is stored per server and cleared with the cache")
  func comparedAt() async throws {
    #expect(try await database.attributesComparedAt(serverID: server) == nil)
    let date = Date(timeIntervalSinceReferenceDate: 800_000_000.123456)
    try await database.setAttributesComparedAt(date, serverID: server)
    try await database.setDeltaWatermark(date.addingTimeInterval(1), serverID: server)

    #expect(try await database.attributesComparedAt(serverID: server) == date)
    #expect(try await database.attributesComparedAt(serverID: other) == nil)
    #expect(try await database.deltaWatermark(serverID: server) == date.addingTimeInterval(1))

    try await database.clearCache()
    #expect(try await database.attributesComparedAt(serverID: server) == nil)
  }
}
