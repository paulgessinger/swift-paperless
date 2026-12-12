import Foundation
import GRDB
import Testing

@testable import DataModel
@testable import Persistence

/// `V23` derives columns of `document` and the rows of `document_tag` and
/// `document_custom_field` from `document.data`. These tests cover the backfill
/// and that every write path leaves them equal to `data`.
@Suite("V23 document attribute columns")
struct DocumentAttributeColumnsTests {
  private let server = UUID()
  private let other = UUID()

  // MARK: - Reading the derived state

  private struct Columns: Equatable {
    var correspondent: Int?
    var documentType: Int?
    var storagePath: Int?
    var owner: Int?
    var created: Double?
    var added: Double?
    var pageCount: Int?
  }

  private func columns(_ db: any DatabaseReader, server: UUID, id: UInt) throws -> Columns? {
    try db.read {
      try Row.fetchOne(
        $0, sql: "SELECT * FROM document WHERE server_id = ? AND id = ?", arguments: [server, id]
      ).map {
        Columns(
          correspondent: $0["correspondent"], documentType: $0["document_type"],
          storagePath: $0["storage_path"], owner: $0["owner"], created: $0["created"],
          added: $0["added"], pageCount: $0["page_count"])
      }
    }
  }

  private func tags(_ db: any DatabaseReader, server: UUID, id: UInt) throws -> [Int] {
    try db.read {
      try Int.fetchAll(
        $0,
        sql: "SELECT tag_id FROM document_tag WHERE server_id = ? AND document_id = ? ORDER BY 1",
        arguments: [server, id])
    }
  }

  /// The custom field rows of a document as `field:type:value`, by field.
  private func fields(_ db: any DatabaseReader, server: UUID, id: UInt) throws -> [String] {
    try db.read {
      try String.fetchAll(
        $0,
        sql: """
          SELECT field_id || ':' || typeof(value) || ':' || COALESCE(value, '')
          FROM document_custom_field WHERE server_id = ? AND document_id = ? ORDER BY field_id
          """,
        arguments: [server, id])
    }
  }

  /// How many rows of the derived state differ from what `data` says, in
  /// either direction, over the whole database. Independent of the write path:
  /// it reads `data` itself.
  private func differences(_ db: any DatabaseReader) throws -> Int {
    let tags = "SELECT d.server_id, d.id, t.value FROM document d, json_each(d.data, '$.tags') t"
    let fields = """
      SELECT d.server_id, d.id, json_extract(e.value, '$.field'), json_extract(e.value, '$.value')
      FROM document d, json_each(d.data, '$.customFields') e
      """
    return try db.read {
      try Int.fetchOne(
        $0,
        sql: """
          SELECT
            (SELECT COUNT(*) FROM document WHERE
              correspondent IS NOT json_extract(data, '$.correspondent')
              OR document_type IS NOT json_extract(data, '$.documentType')
              OR storage_path IS NOT json_extract(data, '$.storagePath')
              OR owner IS NOT json_extract(data, '$.owner')
              OR created IS NOT json_extract(data, '$.created')
              OR added IS NOT json_extract(data, '$.added')
              OR page_count IS NOT json_extract(data, '$.pageCount'))
            + (SELECT COUNT(*) FROM (\(tags) EXCEPT SELECT * FROM document_tag))
            + (SELECT COUNT(*) FROM (SELECT * FROM document_tag EXCEPT \(tags)))
            + (SELECT COUNT(*) FROM (\(fields) EXCEPT SELECT * FROM document_custom_field))
            + (SELECT COUNT(*) FROM (SELECT * FROM document_custom_field EXCEPT \(fields)))
          """)!
    }
  }

  private func rowCounts(_ db: any DatabaseReader) throws -> [Int] {
    try db.read { db in
      try ["document", "document_tag", "document_custom_field"].map {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)")!
      }
    }
  }

  // MARK: - Fixtures

  private func makeDatabase() throws -> Persistence.Database {
    let database = try Database.seeded(serverID: server)
    try database.upsertConnection(
      ConnectionRecord(
        id: other, url: URL(string: "https://other.example.com/api/")!,
        user: .init(id: 2, isSuperUser: false, username: "other")))
    return database
  }

  private func entry(_ field: UInt, _ value: CustomFieldRawValue) -> CustomFieldRawEntry {
    CustomFieldRawEntry(field: field, value: value)
  }

  private func document(
    _ id: UInt, tags: [UInt] = [], fields: [CustomFieldRawEntry] = [],
    correspondent: UInt? = nil
  ) -> Document {
    Document(
      id: id, title: "Doc \(id)", documentType: 20, correspondent: correspondent,
      created: Date(timeIntervalSinceReferenceDate: 1000), tags: tags,
      added: Date(timeIntervalSinceReferenceDate: 2000.5),
      modified: Date(timeIntervalSinceReferenceDate: 3000), storagePath: 30, owner: .user(4),
      pageCount: 7, customFields: CustomFieldRawEntryList(fields))
  }

  // MARK: - Backfill

  @Test("the backfill fills columns and rows from rows written before it")
  func backfill() throws {
    var config = Configuration()
    config.prepareDatabase { db in try db.execute(sql: "PRAGMA foreign_keys = ON;") }
    let queue = try DatabaseQueue(configuration: config)
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue, upTo: "v22_add_server_auth_method")

    let full = """
      {"added":2000.5,"correspondent":10,"created":1000,"customFields":[\
      {"field":1,"value":"option-a"},{"field":2,"value":42},{"field":3,"value":1.5},\
      {"field":4,"value":true},{"field":5,"value":null},{"field":6,"value":[8,9]},\
      {"field":7,"value":"2024-03-01"},{"field":8,"value":false}],\
      "documentType":20,"owner":4,"pageCount":7,"storagePath":30,"tags":[3,1,2],"versions":[]}
      """
    // Absent keys and explicit nulls both mean "no value".
    let empty = #"{"created":0,"customFields":[],"owner":null,"tags":[],"versions":[]}"#
    // Not a state the server produces: a repeated tag and a repeated field.
    let repeated = """
      {"created":0,"customFields":[{"field":1,"value":"first"},{"field":1,"value":"second"}],\
      "tags":[5,5],"versions":[]}
      """
    try queue.write { db in
      for id in [server, other] {
        try db.execute(
          sql: """
            INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
            VALUES (?, ?, '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0,
              'recentlyBrowsed')
            """, arguments: [id, "https://\(id).example.com/api/"])
      }
      for (serverID, id, data) in [
        (server, 1, full), (server, 2, empty), (server, 3, repeated), (other, 1, empty),
      ] {
        try db.execute(
          sql: """
            INSERT INTO document (server_id, id, title, notes_count, current_version_id, data)
            VALUES (?, ?, 'T', 0, ?, ?)
            """, arguments: [serverID, id, id, data])
      }
    }
    try migrator.migrate(queue)

    let db = queue
    #expect(
      try columns(db, server: server, id: 1)
        == Columns(
          correspondent: 10, documentType: 20, storagePath: 30, owner: 4, created: 1000,
          added: 2000.5, pageCount: 7))
    #expect(try tags(db, server: server, id: 1) == [1, 2, 3])
    #expect(
      try fields(db, server: server, id: 1) == [
        "1:text:option-a", "2:integer:42", "3:real:1.5", "4:integer:1", "5:null:",
        "6:text:[8,9]", "7:text:2024-03-01", "8:integer:0",
      ])

    #expect(try columns(db, server: server, id: 2) == Columns(created: 0))
    #expect(try tags(db, server: server, id: 2) == [])
    #expect(try fields(db, server: server, id: 2) == [])

    #expect(try tags(db, server: server, id: 3) == [5])
    #expect(try fields(db, server: server, id: 3) == ["1:text:first"])

    // The other server's document 1 has none of server's document 1's values.
    #expect(try columns(db, server: other, id: 1) == Columns(created: 0))
    #expect(try tags(db, server: other, id: 1) == [])
    #expect(try fields(db, server: other, id: 1) == [])
    #expect(try rowCounts(db) == [4, 4, 9])
  }

  // MARK: - Write paths

  @Test("an upsert writes the columns and rows of the object")
  func upsert() async throws {
    let database = try makeDatabase()
    let entries = [
      entry(1, .string("option-a")), entry(2, .integer(42)), entry(3, .float(1.5)),
      entry(4, .boolean(true)), entry(5, .none), entry(6, .idList([8, 9])),
    ]
    let bare = Document(
      id: 2, title: "Bare", created: Date(timeIntervalSinceReferenceDate: 0), tags: [])
    try await database.upsertDocuments(
      [document(1, tags: [3, 1, 2], fields: entries, correspondent: 10), bare], serverID: server)

    let db = database.writer
    #expect(
      try columns(db, server: server, id: 1)
        == Columns(
          correspondent: 10, documentType: 20, storagePath: 30, owner: 4, created: 1000,
          added: 2000.5, pageCount: 7))
    #expect(try tags(db, server: server, id: 1) == [1, 2, 3])
    #expect(
      try fields(db, server: server, id: 1) == [
        "1:text:option-a", "2:integer:42", "3:real:1.5", "4:integer:1", "5:null:",
        "6:text:[8,9]",
      ])
    #expect(try columns(db, server: server, id: 2) == Columns(created: 0))
    #expect(try tags(db, server: server, id: 2) == [])
    #expect(try fields(db, server: server, id: 2) == [])
    #expect(try differences(db) == 0)
  }

  @Test("replacing a row drops the tags, fields and references it no longer has")
  func replace() async throws {
    let database = try makeDatabase()
    try await database.upsertDocuments(
      [
        document(
          1, tags: [1, 2, 3], fields: [entry(1, .string("a")), entry(2, .integer(1))],
          correspondent: 10)
      ], serverID: server)

    var changed = document(1, tags: [2], fields: [entry(2, .string("now text"))])
    changed.storagePath = nil
    changed.owner = .none
    changed.pageCount = nil
    changed.added = nil
    // The delta's write path, which goes through the same row write.
    _ = try await database.applyChangedDocuments(
      [changed], serverID: server, deletions: database.documentDeletionMark())

    let db = database.writer
    #expect(
      try columns(db, server: server, id: 1)
        == Columns(documentType: 20, created: 1000))
    #expect(try tags(db, server: server, id: 1) == [2])
    #expect(try fields(db, server: server, id: 1) == ["2:text:now text"])
    #expect(try differences(db) == 0)
    #expect(try rowCounts(db) == [1, 1, 1])
  }

  @Test("the custom field rewrites keep the rows in step")
  func customFieldRewrites() async throws {
    let database = try makeDatabase()
    func select(_ options: [String]) -> CustomField {
      CustomField(
        id: 1, name: "Status", dataType: .select,
        extraData: .init(selectOptions: options.map { .init(id: $0, label: $0) }))
    }
    let docs = [
      document(1, tags: [1], fields: [entry(1, .string("a")), entry(2, .integer(5))]),
      document(2, tags: [1], fields: [entry(1, .string("b"))]),
      document(3, tags: [1], fields: [entry(2, .integer(6))]),
    ]
    try await database.upsertDocuments(docs, serverID: server)
    try await database.upsertDocuments(docs, serverID: other)

    try await database.saveCustomField(
      select(["b"]), previous: select(["a", "b"]), serverID: server)
    let db = database.writer
    #expect(try fields(db, server: server, id: 1) == ["1:null:", "2:integer:5"])
    #expect(try fields(db, server: server, id: 2) == ["1:text:b"])
    #expect(try fields(db, server: other, id: 1) == ["1:text:a", "2:integer:5"])
    #expect(try differences(db) == 0)

    try await database.deleteCustomField(id: 1, serverID: server)
    #expect(try fields(db, server: server, id: 1) == ["2:integer:5"])
    #expect(try fields(db, server: server, id: 2) == [])
    #expect(try fields(db, server: server, id: 3) == ["2:integer:6"])
    #expect(try fields(db, server: other, id: 2) == ["1:text:b"])
    // The rewrite leaves the rest of the row alone.
    #expect(try tags(db, server: server, id: 1) == [1])
    #expect(try columns(db, server: server, id: 1)?.documentType == 20)
    #expect(try differences(db) == 0)
  }

  @Test("deleting documents, clearing the cache and deleting a server leave no rows behind")
  func deletes() async throws {
    let database = try makeDatabase()
    let docs = [
      document(1, tags: [1, 2], fields: [entry(1, .string("a"))]),
      document(2, tags: [2], fields: [entry(1, .string("b"))]),
    ]
    try await database.upsertDocuments(docs, serverID: server)
    try await database.upsertDocuments(docs, serverID: other)

    try await database.deleteDocuments(serverID: server, removedIDs: [1])
    let db = database.writer
    #expect(try tags(db, server: server, id: 1) == [])
    #expect(try fields(db, server: server, id: 1) == [])
    #expect(try tags(db, server: server, id: 2) == [2])
    // The same id on the other server keeps its rows.
    #expect(try tags(db, server: other, id: 1) == [1, 2])
    #expect(try fields(db, server: other, id: 1) == ["1:text:a"])
    #expect(try differences(db) == 0)
    #expect(try rowCounts(db) == [3, 4, 3])

    #expect(try database.deleteConnection(id: other))
    #expect(try rowCounts(db) == [1, 1, 1])
    #expect(try differences(db) == 0)

    try await database.clearCache()
    #expect(try rowCounts(db) == [0, 0, 0])
  }

  @Test("the same document id on two servers keeps separate columns and rows")
  func perServer() async throws {
    let database = try makeDatabase()
    try await database.upsertDocuments(
      [document(1, tags: [1, 2], fields: [entry(1, .string("a"))], correspondent: 10)],
      serverID: server)
    try await database.upsertDocuments(
      [document(1, tags: [2, 9], fields: [entry(1, .integer(3))], correspondent: 11)],
      serverID: other)
    // Rewriting one server's row leaves the other's rows.
    try await database.upsertDocuments([document(1, tags: [7])], serverID: server)

    let db = database.writer
    #expect(try columns(db, server: server, id: 1)?.correspondent == nil)
    #expect(try tags(db, server: server, id: 1) == [7])
    #expect(try fields(db, server: server, id: 1) == [])
    #expect(try columns(db, server: other, id: 1)?.correspondent == 11)
    #expect(try tags(db, server: other, id: 1) == [2, 9])
    #expect(try fields(db, server: other, id: 1) == ["1:integer:3"])
    #expect(try differences(db) == 0)
  }

  @Test("a seeded database has the derived state")
  func seeded() throws {
    let database = try Database.seeded(
      serverID: server,
      documents: [document(1, tags: [1, 2], fields: [entry(1, .string("a"))], correspondent: 10)])
    let db = database.writer
    #expect(try columns(db, server: server, id: 1)?.correspondent == 10)
    #expect(try tags(db, server: server, id: 1) == [1, 2])
    #expect(try fields(db, server: server, id: 1) == ["1:text:a"])
    #expect(try differences(db) == 0)
  }
}
