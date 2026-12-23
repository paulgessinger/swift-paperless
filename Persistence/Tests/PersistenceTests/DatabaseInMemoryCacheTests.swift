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
        // What the observations and the foreign keys see.
        let live = try await database.writer.read { try ConnectionRecord.fetchAll($0) }
        #expect(live == [expected])
        #expect(try await database.defaultUploadTags(serverID: server) == [3, 7])
        #expect(try await fieldSelections(database, server) == ["detail": ["b", "a"]])
      }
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
      var removed = Set(
        Persistence.Database.cacheTables + Persistence.Database.dependentTables)
      // Rows that cascade from a removed table go with it.
      var foundMore = true
      while foundMore {
        foundMore = false
        for table in tables where !removed.contains(table) {
          let parents = try String.fetchAll(
            db,
            sql: """
              SELECT "table" FROM pragma_foreign_key_list(?) WHERE on_delete = 'CASCADE'
              """,
            arguments: [table])
          if !removed.isDisjoint(with: parents) {
            removed.insert(table)
            foundMore = true
          }
        }
      }
      return Set(tables)
        .subtracting(removed)
        .subtracting(["server", "default_upload_tag", "field_selection"])
    }
    #expect(
      unclassified.isEmpty,
      "Add these to cacheTables or dependentTables, or write them with writeConfiguration")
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

  @Test("A configuration write that fails in memory is rolled back in the file")
  func failedWriteRollsBack() async throws {
    try await withPath { path in
      let server = UUID()
      let database = try Persistence.Database(path: path, keepsCacheInMemory: true)
      try database.upsertConnection(connection(server))
      // Missing in memory only, so the tag's foreign key fails there.
      try await database.writer.write { db in
        try db.execute(sql: "DELETE FROM server")
      }

      await #expect(throws: (any Error).self) {
        try await database.setDefaultUploadTags([3], serverID: server)
      }

      let reopened = try Persistence.Database(path: path)
      #expect(try await reopened.defaultUploadTags(serverID: server).isEmpty)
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
