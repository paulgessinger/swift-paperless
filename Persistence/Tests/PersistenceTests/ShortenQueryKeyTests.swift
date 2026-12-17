import DataModel
import Foundation
import GRDB
import Testing

@testable import Persistence

@Suite("V26 query key")
struct ShortenQueryKeyTests {

  @Test("Lists stored under a 64-digit key are found under the key derived now")
  func storedListsStayValid() throws {
    var config = Configuration()
    config.prepareDatabase { db in
      try db.execute(sql: "PRAGMA foreign_keys = ON;")
      db.add(tokenizer: SimpleSearchTokenizer.self)
    }
    let queue = try DatabaseQueue(configuration: config)
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue, upTo: "v25_promote_document_filter_columns")

    // SHA-256 of the server id, a zero byte and "ordering=-created".
    let server = try #require(UUID(uuidString: "5B1F0C5E-8C0B-4E57-9D0A-2E6E3F1C7A42"))
    let long = "6a0a36c8cf3a759ff0dd30f69783cc5a0c62db374b85b990e4f59952c2a08f5a"
    let key = QueryKey(
      serverID: server,
      filter: FilterState.empty.with {
        $0.sortField = .created
        $0.sortOrder = .descending
      })
    #expect(key.rawValue == "6a0a36c8cf3a759f")

    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', ?, '[]', 0, 'recentlyBrowsed')
          """,
        arguments: [server, #"{"id":1,"isSuperUser":true,"username":"alice","groups":[]}"#])
      for (stored, ids) in [(long, [7, 5, 6]), ("local:other", [7])] {
        for (position, id) in ids.enumerated() {
          try db.execute(
            sql: """
              INSERT INTO query_order (server_id, query_key, position, remote_id)
              VALUES (?, ?, ?, ?)
              """,
            arguments: [server, stored, position, id])
        }
        try db.execute(
          sql: "INSERT INTO query_meta (server_id, query_key, total_count) VALUES (?, ?, ?)",
          arguments: [server, stored, ids.count])
      }
      try db.execute(
        sql: """
          INSERT INTO query_sync_error (server_id, query_key, message, failed_at)
          VALUES (?, ?, 'failed', 0)
          """,
        arguments: [server, long])
    }
    try migrator.migrate(queue)

    func ids(_ key: String) throws -> [Int] {
      try queue.read { db in
        try Int.fetchAll(
          db, sql: "SELECT remote_id FROM query_order WHERE query_key = ? ORDER BY position",
          arguments: [key])
      }
    }
    #expect(try ids(key.rawValue) == [7, 5, 6])
    #expect(try ids("local:other") == [7])
    #expect(try ids(long).isEmpty)
    let status = try queue.read { db in
      try Database.fetchQueryStatus(db, queryKey: key, serverID: server)
    }
    #expect(status.totalCount == 3)
    let failed = try queue.read { db in
      try String.fetchAll(db, sql: "SELECT query_key FROM query_sync_error")
    }
    #expect(failed == [key.rawValue])
  }
}
