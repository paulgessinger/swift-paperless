import DataModel
import Foundation
import GRDB
import Testing

@testable import Persistence

/// `V25` moves what a filter reads out of `document.data`: single values into
/// columns, tags into `document_tag`. Covers the backfill, which runs once
/// against rows written with those values in the JSON, and the tag rows of
/// rows written since.
@Suite("V25 document filter columns")
struct DocumentFilterColumnTests {
  private let server = UUID()

  private func queueAtV24() throws -> DatabaseQueue {
    var config = Configuration()
    config.prepareDatabase { db in
      try db.execute(sql: "PRAGMA foreign_keys = ON;")
      db.add(tokenizer: SimpleSearchTokenizer.self)
    }
    let queue = try DatabaseQueue(configuration: config)
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue, upTo: "v24_create_text_index")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, ?, ?, '[]', 0, 'recentlyBrowsed')
          """,
        arguments: [
          server, "https://example.com/api/",
          #"{"id":1,"isSuperUser":true,"username":"alice","groups":[]}"#,
        ])
    }
    return queue
  }

  private func finishMigrating(_ queue: DatabaseQueue) throws {
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue)
  }

  private func tagRows(_ reader: any DatabaseReader, document: Int) throws -> [Int] {
    try reader.read { db in
      try Int.fetchAll(
        db, sql: "SELECT tag_id FROM document_tag WHERE document_id = ? ORDER BY position",
        arguments: [document])
    }
  }

  @Test("The backfill moves the values out of the JSON and reads back as the same document")
  func backfill() throws {
    let queue = try queueAtV24()
    // A build before V25 stored the day as its local midnight.
    let created = Calendar.current.date(from: DateComponents(year: 2024, month: 3, day: 10))!
    try queue.write { db in
      // The payloads a build before V25 wrote: one with every value, one bare.
      for (id, data) in [
        (
          1,
          #"""
          {"added":10.5,"correspondent":3,"created":\#(created.timeIntervalSinceReferenceDate),
          "customFields":[{"field":2,"value":"x"},{"field":6,"value":null},
          {"field":7,"value":[4,5]},{"field":8,"value":1.5},{"field":9,"value":true}],
          "documentType":4,
          "originalFileName":"a.pdf","owner":7,"pageCount":2,"storagePath":5,"tags":[9,8],
          "versions":[]}
          """#
        ),
        (2, #"{"created":0,"customFields":[],"owner":null,"tags":[],"versions":[]}"#),
      ] {
        try db.execute(
          sql: "INSERT INTO document (server_id, id, title, data) VALUES (?, ?, ?, ?)",
          arguments: [server, id, "doc-\(id)", data])
      }
    }
    try finishMigrating(queue)

    let documents = try queue.read { db in
      try Database.documents(db, from: DocumentRecord.order(Column("id")).fetchAll(db))
    }
    let full = try #require(documents.first)
    #expect(full.correspondent == 3)
    #expect(full.documentType == 4)
    #expect(full.storagePath == 5)
    #expect(full.owner == .user(7))
    #expect(full.created == created)
    #expect(
      full.customFields.values == [
        .init(field: 2, value: .string("x")), .init(field: 6, value: .none),
        .init(field: 7, value: .idList([4, 5])), .init(field: 8, value: .float(1.5)),
        .init(field: 9, value: .boolean(true)),
      ])
    #expect(full.added == Date(timeIntervalSinceReferenceDate: 10.5))
    #expect(full.pageCount == 2)
    #expect(full.tags == [9, 8])
    #expect(full.originalFileName == "a.pdf")

    let bare = try #require(documents.last)
    #expect(bare.correspondent == nil)
    #expect(bare.owner == Owner.none)
    #expect(bare.added == nil)
    #expect(bare.tags.isEmpty)

    let keys = try queue.read { db in
      try String.fetchAll(
        db, sql: "SELECT DISTINCT key FROM document, json_each(document.data) ORDER BY key")
    }
    #expect(keys == ["originalFileName", "versions"])
    let day = try queue.read { db in
      try String.fetchOne(db, sql: "SELECT created FROM document WHERE id = 1")
    }
    #expect(day == "2024-03-10")
  }

  @Test("Custom field values are rows, read back as stored, replaced on a rewrite")
  func customFields() async throws {
    let database = try Database.seeded(serverID: server)
    func doc(_ entries: [CustomFieldRawEntry]) -> Document {
      Document(
        id: 1, title: "d", created: Date(timeIntervalSince1970: 0), tags: [],
        customFields: CustomFieldRawEntryList(entries))
    }
    let entries: [CustomFieldRawEntry] = [
      .init(field: 4, value: .string("a \"quoted\" value")), .init(field: 2, value: .integer(7)),
      .init(field: 3, value: .none), .init(field: 5, value: .idList([1, 2])),
      .init(field: 6, value: .boolean(false)),
    ]

    try await database.upsertDocuments([doc(entries)], serverID: server)
    #expect(try await database.document(serverID: server, id: 1)?.customFields.values == entries)

    try await database.upsertDocuments([doc([entries[1]])], serverID: server)
    #expect(
      try await database.document(serverID: server, id: 1)?.customFields.values == [entries[1]])
  }

  @Test("A day reads back as the same day")
  func created() async throws {
    let database = try Database.seeded(serverID: server)
    let day = Calendar.current.date(from: DateComponents(year: 2023, month: 12, day: 31))!
    try await database.upsertDocuments(
      [Document(id: 1, title: "d", created: day, tags: [])], serverID: server)
    #expect(try await database.document(serverID: server, id: 1)?.created == day)
    let stored = try await database.writer.read { db in
      try String.fetchOne(db, sql: "SELECT created FROM document WHERE id = 1")
    }
    #expect(stored == "2023-12-31")
  }

  @Test("A day is Gregorian whatever calendar the device uses")
  func gregorianDay() throws {
    #expect(DocumentDay.calendar.identifier == .gregorian)
    var gregorian = Calendar(identifier: .gregorian)
    gregorian.timeZone = .current
    let day = try #require(gregorian.date(from: DateComponents(year: 2024, month: 3, day: 10)))
    #expect(DocumentDay(day).description == "2024-03-10")
    #expect(DocumentDay("2024-03-10")?.date() == day)
  }

  @Test("A document's tags are its rows, in order, replaced on a rewrite and gone with it")
  func tags() async throws {
    let database = try Database.seeded(serverID: server)
    func doc(_ tags: [UInt]) -> Document {
      Document(id: 1, title: "d", created: Date(timeIntervalSince1970: 0), tags: tags)
    }

    try await database.upsertDocuments([doc([9, 3, 5])], serverID: server)
    #expect(try tagRows(database.writer, document: 1) == [9, 3, 5])
    #expect(try await database.document(serverID: server, id: 1)?.tags == [9, 3, 5])

    try await database.upsertDocuments([doc([5])], serverID: server)
    #expect(try tagRows(database.writer, document: 1) == [5])

    try await database.deleteDocuments(serverID: server, removedIDs: [1])
    #expect(try tagRows(database.writer, document: 1).isEmpty)
  }
}
