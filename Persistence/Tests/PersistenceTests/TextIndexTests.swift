import Common
import DataModel
import Foundation
import Testing

@testable import Persistence

/// The full-text index over the stored texts: indexed as a text is stored,
/// dropped with its `file` row, and caught up by the ``TextIndexer``.
@Suite("Text index")
struct TextIndexTests {
  private func date(_ t: TimeInterval) -> Date { FileFixtures.date(t) }
  private func doc(_ id: UInt) -> Document { FileFixtures.doc(id) }
  private func key(_ server: UUID, _ version: UInt) -> ContentStore.Key {
    FileFixtures.key(server, version, .content)
  }

  private func storeText(
    _ database: Database, _ key: ContentStore.Key, _ text: String?, checksum: String? = nil,
    storedAt: Date = FileFixtures.date(1), withText: Bool = true
  ) async throws {
    try await database.recordFile(
      key, documentID: key.versionID, size: 10, modified: date(1),
      checksum: checksum ?? text.map(ContentStore.checksum(of:)), storedAt: storedAt,
      lastAccessedAt: nil, text: withText ? text : nil)
  }

  private func entries(_ database: Database) async throws -> (index: Int, fts: Int) {
    try await database.writer.read { db in
      (
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM text_index") ?? 0,
        // Contentless: the rows are counted from the index's own record of them.
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM text_fts_docsize") ?? 0
      )
    }
  }

  @Test("v23 creates the index, keyed into file")
  func schema() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      #expect(try db.tableExists("text_index"))
      #expect(try db.tableExists("text_fts"))
      #expect(try db.tableExists("text_fts_vocab"))
      let foreignKey = try #require(try db.foreignKeys(on: "text_index").first)
      #expect(foreignKey.destinationTable == "file")
      #expect(foreignKey.originColumns == ["server_id", "version_id", "kind"])
    }
  }

  @Test("A stored text is found by parts of its terms, on its own server only")
  func search() async throws {
    let server = UUID()
    let other = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    try FileFixtures.addServer(other, to: database)
    try await database.upsertDocuments([doc(1)], serverID: other)

    try await storeText(database, key(server, 1), "Die Krankenversicherung, Rechnung 12.03.2024")
    try await storeText(database, key(server, 2), "Stromrechnung der Stadtwerke Müller, Straße")
    try await storeText(database, key(other, 1), "Rechnung")

    #expect(try await database.documentIDs(matching: "rechnung", serverID: server) == [1, 2])
    #expect(try await database.documentIDs(matching: "VERSICHERUNG", serverID: server) == [1])
    #expect(try await database.documentIDs(matching: "strom stadt", serverID: server) == [2])
    #expect(try await database.documentIDs(matching: "strom kranken", serverID: server).isEmpty)
    #expect(try await database.documentIDs(matching: "muller", serverID: server) == [2])
    #expect(try await database.documentIDs(matching: "strasse", serverID: server) == [2])
    #expect(try await database.documentIDs(matching: "03.2024", serverID: server) == [1])
    #expect(try await database.documentIDs(matching: "rung,", serverID: server) == [1])
    #expect(try await database.documentIDs(matching: "rechnung", serverID: other) == [1])
    #expect(try await database.documentIDs(matching: "nichts", serverID: server).isEmpty)
    #expect(try await database.documentIDs(matching: " \n ", serverID: server).isEmpty)
  }

  @Test("A term of digits in a longer query only matches at a term's start or after punctuation")
  func boundedDigits() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    try await storeText(database, key(server, 1), "Rechnung 16")
    try await storeText(database, key(server, 2), "Rechnung RE/6")

    #expect(try await database.documentIDs(matching: "6", serverID: server) == [1, 2])
    #expect(try await database.documentIDs(matching: "rechnung 6", serverID: server) == [2])
    #expect(try await database.documentIDs(matching: "rechnung 16", serverID: server) == [1])
  }

  @Test("Composition doesn't matter, and folding can leave a term uppercase")
  func folding() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    try await storeText(database, key(server, 1), "किताब nai\u{0308}ve")
    // A small capital folds to an uppercase letter, after lowercasing.
    try await storeText(database, key(server, 2), "\u{1D00}bc")
    #expect(try await database.documentIDs(matching: "किताब", serverID: server) == [1])
    #expect(try await database.documentIDs(matching: "naïve", serverID: server) == [1])
    #expect(try await database.documentIDs(matching: "nai\u{0308}", serverID: server) == [1])
    #expect(try await database.documentIDs(matching: "\u{1D00}b", serverID: server) == [2])
    #expect(try await database.documentIDs(matching: "abc", serverID: server).isEmpty)
  }

  @Test("An empty text is indexed too, so it counts as covered")
  func emptyText() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    try await storeText(database, key(server, 1), "")
    #expect(try await entries(database) == (1, 1))
    #expect(try await database.countTextsAwaitingIndex() == 0)
  }

  @Test("A replaced text replaces its entry; the same text again and a row without one keep it")
  func replace() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let key = key(server, 1)

    try await storeText(database, key, "alpha")
    let id = try await database.writer.read { db in
      try Int64.fetchOne(db, sql: "SELECT id FROM text_index")
    }
    try await storeText(database, key, "alpha", storedAt: date(2))
    try await storeText(database, key, nil, checksum: ContentStore.checksum(of: "alpha"))
    #expect(
      try await database.writer.read { db in
        try Int64.fetchOne(db, sql: "SELECT id FROM text_index")
      } == id)
    #expect(try await database.documentIDs(matching: "alpha", serverID: server) == [1])

    try await storeText(database, key, "beta", storedAt: date(3))
    #expect(try await database.documentIDs(matching: "alpha", serverID: server).isEmpty)
    #expect(try await database.documentIDs(matching: "beta", serverID: server) == [1])
    #expect(try await entries(database) == (1, 1))

    // Replaced without its text: the old words go, and it awaits the indexer.
    try await storeText(database, key, "gamma", storedAt: date(4), withText: false)
    #expect(try await database.documentIDs(matching: "beta", serverID: server).isEmpty)
    #expect(try await database.textsAwaitingIndex(limit: 10).map(\.key) == [key])
    try await storeText(database, key, "delta", checksum: "", storedAt: date(5))
    try await database.recordFile(
      key, documentID: 1, size: 10, modified: date(1), checksum: nil, storedAt: date(6),
      lastAccessedAt: nil)
    #expect(try await database.documentIDs(matching: "delta", serverID: server).isEmpty)
  }

  @Test("Only a document's current version is found")
  func currentVersion() async throws {
    let server = UUID()
    let database = try Database.seeded(
      serverID: server, documents: [FileFixtures.versioned(1, versions: [1, 5])])
    try await storeText(database, key(server, 1), "old")
    try await storeText(database, key(server, 5), "new")

    #expect(try await database.documentIDs(matching: "old", serverID: server).isEmpty)
    #expect(try await database.documentIDs(matching: "new", serverID: server) == [1])
  }

  @Test("An entry goes with its file row, whichever way the row goes")
  func removal() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2), doc(3)])
    for id: UInt in [1, 2, 3, 4] {
      try await storeText(database, key(server, id), "word\(id)")
    }
    #expect(try await database.textIndexBytes() > 0)

    // Document 4 isn't cached: unreferenced, as the reclaimer finds it.
    try await database.deleteFiles(database.unreferencedFiles())
    try await database.deleteFile(key(server, 1))
    // Never accessed and not pinned in this mode.
    let claimed = try await database.claimUnopenedFiles(serverID: server)
    #expect(Set(claimed.compactMap(\.key)) == [key(server, 2), key(server, 3)])
    #expect(try await entries(database) == (0, 0))

    try await storeText(database, key(server, 1), "again")
    try await database.clearCache()
    #expect(try await entries(database) == (0, 0))

    let database2 = try Database.seeded(serverID: server, documents: [doc(1)])
    try await storeText(
      database2, key(server, 1), (1...1000).map { "w\($0)" }.joined(separator: " "))
    let bytes = try await database2.textIndexBytes()
    _ = try database2.deleteConnection(id: server)
    #expect(try await entries(database2) == (0, 0))
    // Removed words take space until the segments holding them are merged.
    try await database2.optimizeTextIndex()
    #expect(try await database2.textIndexBytes() < bytes / 10)
  }

  @Test("The reclaimer indexes what it records, and frees the index when the files go")
  func reclaimer() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try FileFixtures.makeStore()
    let reclaimer = ContentReclaimer(database: database, store: store)
    let text = (1...1000).map { "w\($0)" }.joined(separator: " ")
    try store.storeText(text, for: key(server, 1))

    try await reclaimer.recordText(
      text, at: key(server, 1), documentID: 1, size: 10, modified: date(1),
      checksum: ContentStore.checksum(of: text), storedAt: Date(), accessed: false)
    #expect(try await database.documentIDs(matching: "w500", serverID: server) == [1])
    let bytes = try await database.textIndexBytes()

    try await reclaimer.removeAllFiles(serverID: server)
    #expect(try await database.documentIDs(matching: "w500", serverID: server).isEmpty)
    #expect(try await database.textIndexBytes() < bytes / 10)
  }

  @Test("Only texts are indexed")
  func otherKinds() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    try await database.recordFile(
      FileFixtures.key(server, 1, .archive), documentID: 1, size: 10, modified: date(1),
      checksum: nil, storedAt: date(1), lastAccessedAt: nil, text: "archive")
    #expect(try await entries(database) == (0, 0))
  }

  // MARK: - Catching up

  @Test("Texts stored without being indexed are awaiting, and indexed only while their row holds")
  func awaiting() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    try await storeText(database, key(server, 1), "one", withText: false)
    try await storeText(database, key(server, 2), "two")
    // The row now names another text than the entry.
    try await storeText(database, key(server, 2), "zwei", storedAt: date(2), withText: false)

    let awaiting = try await database.textsAwaitingIndex(limit: 10)
    #expect(awaiting.map(\.key) == [key(server, 2), key(server, 1)])
    #expect(try await database.countTextsAwaitingIndex() == 2)

    // Re-stored since it was read: skipped, even at the same date.
    try await storeText(database, key(server, 1), "eins", storedAt: date(1), withText: false)
    let written = try await database.indexTexts(awaiting.map { ($0, "stale") })
    #expect(written == 1)
    #expect(try await database.documentIDs(matching: "stale", serverID: server) == [2])
    #expect(try await database.textsAwaitingIndex(limit: 10).map(\.key) == [key(server, 1)])
  }

  @Test("The indexer indexes every stored text once, however many share a date")
  func indexer() async throws {
    let server = UUID()
    let ids = Array(UInt(1)...150)
    let database = try Database.seeded(serverID: server, documents: ids.map(doc))
    let store = try FileFixtures.makeStore()
    for id in ids where id != 150 {
      try store.storeText("text\(id) common", for: key(server, id))
      try await storeText(database, key(server, id), "text\(id) common", withText: false)
    }
    // A row whose file is gone.
    try await storeText(database, key(server, 150), "missing", withText: false)

    let indexer = TextIndexer(database: database, store: store)
    let report = await indexer.run()
    #expect(report.indexed == 149)
    #expect(report.unreadable == 1)
    #expect(try await database.documentIDs(matching: "common", serverID: server).count == 149)
    #expect(try await database.documentIDs(matching: "text77", serverID: server) == [77])

    let again = await indexer.run()
    #expect(again.indexed == 0)
    #expect(again.unreadable == 1)
  }
}

extension Database {
  fileprivate func documentIDs(matching query: String, serverID: UUID) async throws -> [UInt] {
    try await documents(matchingText: query, serverID: serverID).map(\.documentID)
  }
}
