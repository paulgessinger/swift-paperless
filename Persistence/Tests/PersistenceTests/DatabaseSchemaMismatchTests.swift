import Foundation
import GRDB
import Testing

@testable import Persistence

@Suite("Opening a database with a mismatched schema")
struct DatabaseSchemaMismatchTests {
  /// A database with one server, further migrated by `sql` under `migration`.
  private func withDatabase(
    sql: String, migration: String?, _ body: (URL, UUID) throws -> Void
  ) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("schema-mismatch-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("swift-paperless.sqlite")
    let server = UUID()
    do {
      let database = try Persistence.Database(path: path)
      try database.upsertConnection(
        ConnectionRecord(
          id: server, url: URL(string: "https://paperless.example.com/api/")!,
          user: .init(id: 1, isSuperUser: false, username: "alice")))
      try database.writer.write { db in
        try db.execute(sql: sql)
        if let migration {
          try db.execute(
            sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [migration])
        }
      }
    }
    try body(path, server)
  }

  /// The migrations named by the mismatch that opening `path` throws.
  private func mismatch(opening path: URL) throws -> [String]? {
    do {
      _ = try Persistence.Database(path: path)
      return nil
    } catch Persistence.DatabaseError.schemaMismatch(let unknownMigrations) {
      return unknownMigrations
    }
  }

  #if DEBUG
    @Test("An unknown migration is reported, and the data is left alone")
    func unknownMigration() throws {
      try withDatabase(
        sql: "ALTER TABLE server ADD COLUMN future TEXT", migration: "v999_future"
      ) { path, server in
        #expect(try mismatch(opening: path) == ["v999_future"])

        let database = try Persistence.Database(path: path, opensMismatchedSchema: true)
        #expect(try database.connection(id: server) != nil)

        let inMemory = try Persistence.Database(
          path: path, keepsCacheInMemory: true, opensMismatchedSchema: true)
        #expect(try inMemory.connection(id: server) != nil)
      }
    }

    @Test("An edited migration is reported without a name")
    func editedMigration() throws {
      try withDatabase(
        sql: "ALTER TABLE server ADD COLUMN edited TEXT", migration: nil
      ) { path, server in
        let unknown = try mismatch(opening: path)
        #expect(unknown == [])

        let database = try Persistence.Database(path: path, opensMismatchedSchema: true)
        #expect(try database.connection(id: server) != nil)
      }
    }
  #endif

  @Test("A matching schema opens")
  func matching() throws {
    try withDatabase(sql: "", migration: nil) { path, _ in
      let unknown = try mismatch(opening: path)
      #expect(unknown == nil)
    }
  }
}
