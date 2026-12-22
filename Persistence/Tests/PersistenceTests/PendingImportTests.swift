import DataModel
import Foundation
import GRDB
import Testing

@testable import Persistence

@Suite("Pending imports")
struct PendingImportTests {
  private let server = UUID()
  private let other = UUID()

  private func makeDatabase() throws -> Persistence.Database {
    let database = try Persistence.Database.seeded(serverID: server)
    try database.upsertConnection(
      ConnectionRecord(
        id: other, url: URL(string: "https://other.example.com/api/")!,
        user: .init(id: 1, isSuperUser: false, username: "alice")))
    return database
  }

  private func pending(
    server: UUID, state: PendingImportRecord.State = .draft, files: Int = 1,
    createdAt: Date = Date(timeIntervalSinceReferenceDate: 1000)
  ) -> PendingImport {
    var record = PendingImportRecord(
      serverId: server, origin: .shareExtension, sourceApp: "Files", createdAt: createdAt)
    record.state = state
    return PendingImport(
      record: record,
      files: (0..<files).map { index in
        PendingImportFileRecord(
          importId: record.id, position: index, originalFilename: "scan \(index).jpg",
          storedName: "\(index).jpg", byteSize: 1234, pageCount: 1, type: "public.jpeg")
      })
  }

  @Test("v28 creates the import tables, cascading from server and import")
  func v28CreatesPendingImport() throws {
    let database = try Persistence.Database.inMemory()
    try database.writer.read { db in
      let columns = try db.columns(in: "pending_import")
      #expect(
        Set(columns.map(\.name)) == [
          "id", "server_id", "state", "origin", "source_app", "batch_id", "batch_position",
          "metadata", "created_at", "updated_at", "queued_at", "upload_started_at",
          "heartbeat_at", "accepted_at", "finished_at", "seen_at", "attempt_count",
          "upload_filename", "task_uuid", "document_id", "duplicate_of", "error_kind",
          "error_message", "error_status", "server_reached",
        ])
      #expect(try db.primaryKey("pending_import").columns == ["id"])
      #expect(Set(try db.foreignKeys(on: "pending_import").map(\.destinationTable)) == ["server"])
      let queuedAt = try #require(columns.first(where: { $0.name == "queued_at" }))
      #expect(queuedAt.type.uppercased() == "REAL")
      #expect(!queuedAt.isNotNull)

      #expect(
        Set(try db.columns(in: "pending_import_file").map(\.name)) == [
          "id", "import_id", "position", "original_filename", "stored_name", "byte_size",
          "page_count", "type",
        ])
      #expect(
        Set(try db.foreignKeys(on: "pending_import_file").map(\.destinationTable))
          == ["pending_import"])
      #expect(
        try db.indexes(on: "pending_import").map(\.columns).contains(["server_id", "state"]))
      #expect(
        try db.indexes(on: "pending_import_file").map(\.columns)
          .contains(["import_id", "position"]))
    }
  }

  @Test("An import round-trips with its metadata, stamps and ordered files")
  func roundTrip() async throws {
    let database = try makeDatabase()
    var item = pending(server: server, files: 3)
    item.record.batchId = UUID()
    item.record.metadata = PendingImportMetadata(
      title: "Invoice", asn: 7, created: Date(timeIntervalSince1970: 86_400),
      correspondent: .init(id: 2, name: "ACME"), tags: [.init(id: 5, name: "Inbox")],
      customFields: [.init(field: .init(id: 9, name: "Amount"), value: .float(12.5))],
      useOriginalFilename: true)
    item.record.taskUuid = UUID()
    item.record.errorKind = .http
    item.record.errorStatus = 400
    item.record.serverReached = true
    item.files.reverse()
    try await database.replacePendingImports(inserting: [item])

    let loaded = try #require(try await database.pendingImport(id: item.id))
    #expect(loaded.record == item.record)
    #expect(loaded.files.map(\.position) == [0, 1, 2])

    // Stored as the REAL stamp and the TEXT raw value the schema documents.
    try await database.writer.read { db in
      let row = try #require(try Row.fetchOne(db, sql: "SELECT * FROM pending_import"))
      #expect(row["created_at"] as Double == 1000)
      #expect(row["state"] as String == "draft")
      #expect(row["origin"] as String == "share_extension")
    }
  }

  @Test("Metadata written without newer keys still decodes")
  func metadataDecodesWithMissingKeys() throws {
    let decoded = try JSONDecoder().decode(
      PendingImportMetadata.self, from: Data(#"{"title":"Scan"}"#.utf8))
    #expect(decoded == PendingImportMetadata(title: "Scan"))
  }

  @Test("Listing filters by server and state, in creation order")
  func listing() async throws {
    let database = try makeDatabase()
    let late = pending(server: server, createdAt: Date(timeIntervalSinceReferenceDate: 2000))
    let early = pending(server: server, state: .queued)
    let foreign = pending(server: other)
    try await database.replacePendingImports(inserting: [late, early, foreign])

    #expect(try await database.pendingImports(serverID: server).map(\.id) == [early.id, late.id])
    #expect(try await database.pendingImports(states: [.queued]).map(\.id) == [early.id])
    #expect(try await database.pendingImports().count == 3)
  }

  @Test("The next queued import is the one saved first")
  func nextQueued() async throws {
    let database = try makeDatabase()
    var first = pending(server: server, state: .queued)
    first.record.queuedAt = Date(timeIntervalSinceReferenceDate: 50)
    var second = pending(server: server, state: .queued)
    second.record.queuedAt = Date(timeIntervalSinceReferenceDate: 60)
    try await database.replacePendingImports(
      inserting: [second, first, pending(server: server), pending(server: other, state: .queued)])

    #expect(try await database.nextQueuedPendingImport(serverID: server)?.id == first.id)
  }

  @Test("An update that throws leaves every row of the call unchanged")
  func updateIsAtomic() async throws {
    struct Refused: Error {}
    let database = try makeDatabase()
    let first = pending(server: server)
    let second = pending(server: server, state: .queued)
    try await database.replacePendingImports(inserting: [first, second])

    await #expect(throws: Refused.self) {
      try await database.updatePendingImports(ids: [first.id, second.id]) { record in
        guard record.state == .draft else { throw Refused() }
        record.state = .queued
      }
    }
    #expect(try await database.pendingImport(id: first.id)?.record.state == .draft)

    await #expect(throws: PendingImportError.notFound(other)) {
      try await database.updatePendingImport(id: other) { $0.state = .queued }
    }

    let updated = try await database.updatePendingImport(id: first.id) { $0.state = .queued }
    #expect(updated.state == .queued)
    #expect(try await database.pendingImport(id: first.id)?.record.state == .queued)
  }

  @Test("Replacing swaps imports and their files in one step")
  func replace() async throws {
    let database = try makeDatabase()
    let old = pending(server: server, files: 2)
    try await database.replacePendingImports(inserting: [old])

    let merged = pending(server: server, files: 2)
    try await database.replacePendingImports(deleting: [old.id], inserting: [merged])

    #expect(try await database.pendingImports().map(\.id) == [merged.id])
    let fileCount = try await database.writer.read { db in
      try PendingImportFileRecord.fetchCount(db)
    }
    #expect(fileCount == 2)
  }

  @Test("Setting the files replaces an import's file rows")
  func setFiles() async throws {
    let database = try makeDatabase()
    let item = pending(server: server, files: 3)
    try await database.replacePendingImports(inserting: [item])

    var kept = [item.files[2], item.files[0]]
    kept[0].position = 0
    kept[1].position = 1
    try await database.setPendingImportFiles(kept, importID: item.id)

    #expect(try await database.pendingImport(id: item.id)?.files == kept)
  }

  @Test("Imports survive a cache wipe; removing the server drops them and their files")
  func survivesWipeNotServerRemoval() async throws {
    let database = try makeDatabase()
    let item = pending(server: server, files: 2)
    let foreign = pending(server: other)
    try await database.replacePendingImports(inserting: [item, foreign])

    try await database.clearCache()
    #expect(try await database.pendingImports().count == 2)

    try database.deleteConnection(id: server)
    #expect(try await database.pendingImports().map(\.id) == [foreign.id])
    let files = try await database.writer.read { db in
      try PendingImportFileRecord.fetchAll(db)
    }
    #expect(files.map(\.importId) == [foreign.id])
  }

  @Test("Unsent counts leave out what the server already has")
  func unsentCounts() async throws {
    let database = try makeDatabase()
    try await database.replacePendingImports(
      inserting: [
        pending(server: server), pending(server: server, state: .failed),
        pending(server: server, state: .accepted), pending(server: server, state: .consumed),
        pending(server: other, state: .uploading),
      ])

    #expect(try await database.unsentPendingImportCounts() == [server: 2, other: 1])
  }

  @Test("Deleting reports the ids that existed; consumed history is pruned by age")
  func deleting() async throws {
    let database = try makeDatabase()
    var old = pending(server: server, state: .consumed)
    old.record.finishedAt = Date(timeIntervalSinceReferenceDate: 10)
    var recent = pending(server: server, state: .consumed)
    recent.record.finishedAt = Date(timeIntervalSinceReferenceDate: 500)
    let draft = pending(server: server)
    try await database.replacePendingImports(inserting: [old, recent, draft])

    let pruned = try await database.deleteConsumedPendingImports(
      finishedBefore: Date(timeIntervalSinceReferenceDate: 100))
    #expect(pruned == [old.id])

    #expect(try await database.deletePendingImports(ids: [draft.id, old.id]) == [draft.id])
    #expect(try await database.pendingImports().map(\.id) == [recent.id])
  }

  @Test("A replace that requires a state refuses imports in another, and changes nothing")
  func replaceRequiringState() async throws {
    let database = try makeDatabase()
    let draft = pending(server: server)
    let queued = pending(server: server, state: .queued)
    try await database.replacePendingImports(inserting: [draft, queued])
    let merged = pending(server: server)

    await #expect(throws: PendingImportError.unexpectedState(queued.id, .queued)) {
      try await database.replacePendingImports(
        deleting: [draft.id, queued.id], inserting: [merged], requiring: .draft)
    }
    #expect(try await database.pendingImports().map(\.id) == [draft.id, queued.id])

    try await database.replacePendingImports(
      deleting: [draft.id], inserting: [merged], requiring: .draft)
    #expect(Set(try await database.pendingImports().map(\.id)) == [queued.id, merged.id])
  }

  @Test("Deleting can be limited to imports in given states")
  func deleteInStates() async throws {
    let database = try makeDatabase()
    let draft = pending(server: server)
    let queued = pending(server: server, state: .queued)
    try await database.replacePendingImports(inserting: [draft, queued])

    let deleted = try await database.deletePendingImports(
      ids: [draft.id, queued.id], inStates: [.draft])

    #expect(deleted == [draft.id])
    #expect(try await database.pendingImports().map(\.id) == [queued.id])
  }

  @Test("Marking as seen stamps the consumed imports once")
  func markSeen() async throws {
    let database = try makeDatabase()
    let consumed = pending(server: server, state: .consumed)
    var seen = pending(server: server, state: .consumed)
    seen.record.seenAt = Date(timeIntervalSinceReferenceDate: 5)
    let failed = pending(server: server, state: .failed)
    try await database.replacePendingImports(inserting: [consumed, seen, failed])

    try await database.markConsumedPendingImportsSeen(at: Date(timeIntervalSinceReferenceDate: 9))

    #expect(
      try await database.pendingImport(id: consumed.id)?.record.seenAt
        == Date(timeIntervalSinceReferenceDate: 9))
    #expect(
      try await database.pendingImport(id: seen.id)?.record.seenAt
        == Date(timeIntervalSinceReferenceDate: 5))
    #expect(try await database.pendingImport(id: failed.id)?.record.seenAt == nil)
  }

  @Test("The observation emits the current list and then every change")
  func observation() async throws {
    let database = try makeDatabase()
    let item = pending(server: server)
    var iterator = database.observePendingImports().makeAsyncIterator()
    #expect(try await iterator.next() == [])

    try await database.replacePendingImports(inserting: [item])
    #expect(try await iterator.next() == [item])

    try await database.updatePendingImport(id: item.id) { $0.state = .queued }
    #expect(try await iterator.next()?.first?.record.state == .queued)
  }
}
