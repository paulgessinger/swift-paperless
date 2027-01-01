import Common
import DataModel
import Foundation
import GRDB
import SwiftUI
import Testing

@testable import Persistence

@Suite("Database with its cache in memory")
struct DatabaseInMemoryCacheTests {
  // MARK: - Helpers

  private func withPath(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("in-memory-cache-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory.appendingPathComponent("swift-paperless.sqlite"))
  }

  private func connection(_ id: UUID) -> ConnectionRecord {
    ConnectionRecord(
      id: id,
      url: URL(string: "https://paperless.example.com/api/")!,
      friendlyName: "Home server",
      user: .init(id: 1, isSuperUser: false, username: "alice"),
      offlineBrowsingMode: "entireLibrary")
  }

  private func tag(_ id: UInt, _ name: String) -> DataModel.Tag {
    DataModel.Tag(
      id: id, isInboxTag: false, name: name, slug: name.lowercased(),
      color: Color(hex: "#3366cc")!.hex, match: "m", matchingAlgorithm: .auto,
      isInsensitive: true, parent: nil)
  }

  private func fieldSelections(
    _ database: Persistence.Database, _ serverID: UUID
  ) async throws -> [String: [String]] {
    for try await value in database.observeFieldSelections(serverID: serverID) { return value }
    return [:]
  }

  /// Whether `text` is anywhere in the database file or its sidecars.
  private func filesContain(_ text: String, at path: URL) throws -> Bool {
    let files = try FileManager.default.contentsOfDirectory(
      at: path.deletingLastPathComponent(), includingPropertiesForKeys: nil)
    return try files.contains { try Data(contentsOf: $0).range(of: Data(text.utf8)) != nil }
  }

  // MARK: - Tests

  @Test("Connections and their settings persist, whichever way the file is opened next")
  func configurationPersists() async throws {
    try await withPath { path in
      let server = UUID()
      do {
        let database = try Persistence.Database(path: path, keepsCacheInMemory: true)
        try database.upsertConnection(connection(server))
        try database.setNeedsAuth(true, forConnection: server)
        try database.setServerVersions(
          apiVersion: 9, backendVersion: "2.20.0", forConnection: server)
        try await database.setDefaultUploadTags([3, 7], serverID: server)
        try await database.setFieldSelection(["b", "a"], surface: "detail", serverID: server)
      }

      var expected = connection(server)
      expected.needsAuth = true
      expected.apiVersion = 9
      expected.backendVersion = "2.20.0"
      for keepsCacheInMemory in [true, false] {
        let database = try Persistence.Database(
          path: path, keepsCacheInMemory: keepsCacheInMemory)
        #expect(try database.allConnections() == [expected])
        // What the cache's foreign keys and queries see: in memory, a mode that
        // leaves every file to the storage budget.
        var mirrored = expected
        if keepsCacheInMemory { mirrored.offlineBrowsingMode = "recentlyBrowsed" }
        let live = try await database.writer.read { try ConnectionRecord.fetchAll($0) }
        #expect(live == [mirrored])
        #expect(try await database.defaultUploadTags(serverID: server) == [3, 7])
        #expect(try await fieldSelections(database, server) == ["detail": ["b", "a"]])
      }
    }
  }

  @Test("Pending imports stay in the file, shared with other processes, until their server goes")
  func pendingImportsPersist() async throws {
    try await withPath { path in
      let server = UUID()
      let record = PendingImportRecord(serverId: server, origin: .shareExtension)
      let pending = PendingImport(
        record: record,
        files: [
          PendingImportFileRecord(
            importId: record.id, position: 0, originalFilename: "a.pdf", storedName: "a.pdf",
            byteSize: 1, pageCount: 1, type: "com.adobe.pdf")
        ])
      do {
        let app = try Persistence.Database(path: path, keepsCacheInMemory: true)
        try app.upsertConnection(connection(server))
        let shareExtension = try Persistence.Database(path: path, keepsCacheInMemory: true)
        try await shareExtension.replacePendingImports(inserting: [pending])

        #expect(try await app.pendingImport(id: pending.id)?.files.count == 1)
        for try await observed in app.observePendingImports() {
          #expect(observed.map(\.id) == [pending.id])
          break
        }
      }

      for keepsCacheInMemory in [true, false] {
        let reopened = try Persistence.Database(path: path, keepsCacheInMemory: keepsCacheInMemory)
        #expect(try await reopened.pendingImports().map(\.id) == [pending.id])
      }

      let database = try Persistence.Database(path: path, keepsCacheInMemory: true)
      #expect(try database.deleteConnection(id: server))
      #expect(try await database.pendingImports().isEmpty)
    }
  }

  @Test("Cached rows are readable but never reach the file")
  func cacheStaysInMemory() async throws {
    try await withPath { path in
      let server = UUID()
      let name = "canary-\(UUID().uuidString)"
      do {
        let database = try Persistence.Database(path: path, keepsCacheInMemory: true)
        try database.upsertConnection(connection(server))
        try await database.upsertElement(tag(1, name), of: TagRecord.self, serverID: server)

        #expect(
          try await database.elements(TagRecord.self, serverID: server).map(\.name) == [name])
        #expect(try !filesContain(name, at: path))
      }

      let reopened = try Persistence.Database(path: path, keepsCacheInMemory: true)
      #expect(try await reopened.elements(TagRecord.self, serverID: server).isEmpty)
    }
  }

  @Test("Opening removes what the file had cached, its bytes included")
  func openingRemovesTheOldCache() async throws {
    try await withPath { path in
      let server = UUID()
      let name = "canary-\(UUID().uuidString)"
      do {
        let database = try Persistence.Database(path: path)
        try database.upsertConnection(connection(server))
        try await database.replaceElements(
          (1...500).map { tag($0, "\(name)-\($0)") }, of: TagRecord.self, serverID: server)
        try await database.setKeptOffline(serverID: server, documentID: 4, kept: true)
      }
      #expect(try filesContain(name, at: path))

      do {
        let database = try Persistence.Database(path: path, keepsCacheInMemory: true)
        #expect(try database.allConnections() == [connection(server)])
        #expect(try await database.elements(TagRecord.self, serverID: server).isEmpty)
        #expect(try await database.keptOfflineIDs(serverID: server).isEmpty)
        #expect(try !filesContain(name, at: path))
      }

      let onDisk = try Persistence.Database(path: path)
      #expect(try await onDisk.elements(TagRecord.self, serverID: server).isEmpty)
      #expect(try await onDisk.keptOfflineIDs(serverID: server).isEmpty)
    }
  }

  @Test("Every table is either configuration or removed from the file")
  func everyTableIsClassified() async throws {
    let database = try Persistence.Database.inMemory()
    let unclassified = try await database.writer.read { db in
      // `text_fts` and its shadow tables are emptied by their own command.
      let tables = try String.fetchAll(
        db,
        sql: """
          SELECT name FROM sqlite_master
          WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
            AND name <> 'grdb_migrations' AND name NOT LIKE 'text_fts%'
          """)
      return Set(tables)
        .subtracting(Persistence.Database.cacheTables)
        .subtracting(Persistence.Database.dependentTables)
        // Every row cascades from one in `document` or `file`.
        .subtracting(["document_tag", "document_custom_field", "text_index"])
        .subtracting([
          "server", "default_upload_tag", "field_selection", "pending_import",
          "pending_import_file",
        ])
    }
    #expect(
      unclassified.isEmpty,
      """
      User data that exists only on this device: read, observe and write it through \
      `configuration`, and list the table here. Rows that can be fetched again or \
      discarded: add the table to cacheTables or dependentTables, which are emptied in \
      the file on every open.
      """)
  }

  @Test("Deleting a connection removes it from the file and its cached rows from memory")
  func deletingAConnection() async throws {
    try await withPath { path in
      let server = UUID()
      let database = try Persistence.Database(path: path, keepsCacheInMemory: true)
      try database.upsertConnection(connection(server))
      try await database.upsertElement(tag(1, "Tax"), of: TagRecord.self, serverID: server)

      #expect(try database.deleteConnection(id: server))

      #expect(try await database.elements(TagRecord.self, serverID: server).isEmpty)
      let reopened = try Persistence.Database(path: path, keepsCacheInMemory: true)
      #expect(try reopened.allConnections().isEmpty)
    }
  }

  @Test("Opening removes the terms of texts that were already deleted")
  func openingRemovesDeletedTerms() async throws {
    try await withPath { path in
      let server = UUID()
      let term = "canary\(UUID().uuidString.prefix(8).lowercased())"
      do {
        let database = try Persistence.Database(path: path)
        try database.upsertConnection(connection(server))
        try await database.upsertDocuments([FileFixtures.doc(1)], serverID: server)
        try await database.recordFile(
          FileFixtures.key(server, 1, .content), documentID: 1, size: 10,
          modified: FileFixtures.date(1), checksum: ContentStore.checksum(of: term),
          storedAt: FileFixtures.date(1), lastAccessedAt: nil, text: term)
        #expect(try database.deleteConnection(id: server))
      }
      #expect(try filesContain(term, at: path))

      _ = try Persistence.Database(path: path, keepsCacheInMemory: true)
      #expect(try !filesContain(term, at: path))
    }
  }

  @Test("A new observation sees what another process wrote to the file")
  func observationReadsTheFile() async throws {
    try await withPath { path in
      let server = UUID()
      let app = try Persistence.Database(path: path, keepsCacheInMemory: true)
      try app.upsertConnection(connection(server))
      let shareExtension = try Persistence.Database(path: path, keepsCacheInMemory: true)
      try shareExtension.setNeedsAuth(true, forConnection: server)

      var first: [ConnectionRecord]?
      for try await records in app.observeConnections() {
        first = records
        break
      }
      #expect(first?.map(\.needsAuth) == [true])
    }
  }

  @Test("A connection write picks up servers another process added or removed")
  func writeReconcilesServers() async throws {
    try await withPath { path in
      let (kept, removed, added) = (UUID(), UUID(), UUID())
      let app = try Persistence.Database(path: path, keepsCacheInMemory: true)
      for server in [kept, removed] {
        try app.upsertConnection(connection(server))
        try await app.upsertElement(tag(1, "Tax"), of: TagRecord.self, serverID: server)
      }
      let shareExtension = try Persistence.Database(path: path, keepsCacheInMemory: true)
      try shareExtension.upsertConnection(connection(added))
      try shareExtension.deleteConnection(id: removed)

      try app.setNeedsAuth(true, forConnection: kept)

      try await app.upsertDocuments([FileFixtures.doc(1)], serverID: added)
      #expect(try await app.elements(TagRecord.self, serverID: kept).count == 1)
      #expect(try await app.elements(TagRecord.self, serverID: removed).isEmpty)
    }
  }

  @Test("Opening does not wait out the busy timeout to compact the file")
  func compactingDoesNotBlockOpening() async throws {
    try await withPath { path in
      let first = try Persistence.Database(path: path, keepsCacheInMemory: true)
      try first.upsertConnection(connection(UUID()))
      let pool = try #require(first.configurationStore as? DatabasePool)
      // Reads an old state of the file, so the log cannot be truncated.
      let snapshot = try pool.makeSnapshot()

      var second: Persistence.Database?
      let elapsed = try ContinuousClock().measure {
        second = try Persistence.Database(path: path, keepsCacheInMemory: true)
      }
      #expect(elapsed < .seconds(4))

      let timeout = try await second?.configurationStore?.write {
        try Int.fetchOne($0, sql: "PRAGMA busy_timeout")
      }
      #expect(timeout == 5000)
      try snapshot.close()
    }
  }

  @Test("A connection write that fails in memory is rolled back in the file")
  func failedWriteRollsBack() async throws {
    try await withPath { path in
      let server = UUID()
      let database = try Persistence.Database(path: path, keepsCacheInMemory: true)
      try database.upsertConnection(connection(server))
      try await database.writer.write { db in
        try db.execute(
          sql: """
            CREATE TRIGGER reject BEFORE UPDATE ON server
            BEGIN SELECT RAISE(ABORT, 'rejected'); END
            """)
      }

      #expect(throws: (any Error).self) {
        try database.setNeedsAuth(true, forConnection: server)
      }

      let reopened = try Persistence.Database(path: path)
      #expect(try reopened.allConnections() == [connection(server)])
    }
  }

  @Test("The file is still what is measured")
  func diskUsage() async throws {
    try await withPath { path in
      let database = try Persistence.Database(path: path, keepsCacheInMemory: true)
      #expect(database.fileURL?.standardizedFileURL == path.standardizedFileURL)
      #expect(database.diskUsage().bytes > 0)
    }
  }
}
