import DataModel
import Foundation
import GRDB
import os

/// Keeping the cache in memory: the file holds the servers and their settings,
/// and a second, in-memory database with the same schema holds everything
/// cached from the servers.
///
/// Cache tables use the in-memory ``Database/writer``. The configuration tables
/// (`server`, `default_upload_tag`, `field_selection`, `pending_import`,
/// `pending_import_file`) are read, observed and written through
/// ``Database/configuration``. `server` is also mirrored into
/// memory, for the cache's foreign keys and queries, so its writes go through
/// ``Database/writeConnections(_:)``.
///
/// A table with user data that exists only on this device belongs with the
/// configuration tables. Opening empties ``Database/cacheTables`` and
/// ``Database/dependentTables`` in the file, so those are only for rows that can
/// be fetched again or discarded.
extension Database {
  // MARK: - Opening

  /// Rows that are not cache but have no use without it, or describe it: the
  /// documents and views kept offline, and the sync log.
  static let dependentTables = ["kept_offline", "kept_offline_view", "sync_run"]

  /// Remove from the file everything but the configuration tables. Throws if
  /// the rows cannot be deleted. Removing the bytes of rows deleted earlier is
  /// best effort and is tried again on the next open, as another process may be
  /// using the file.
  ///
  /// Runs in full even when the tables are empty: the text index keeps the terms
  /// of deleted entries, and pages in use can hold rows deleted before
  /// `secure_delete` was on.
  static func removeCachedData(from pool: DatabasePool) throws(DatabaseError) {
    do {
      try pool.write { db in
        try deleteCachedRows(db)
        for table in dependentTables {
          try db.execute(sql: "DELETE FROM \(table)")
        }
      }
    } catch {
      Logger.persistence.error("Removing the cached data from the file failed: \(error)")
      throw DatabaseError.operationFailed(operation: "removeCachedData", underlying: error)
    }

    do {
      try pool.writeWithoutTransaction { db in
        // Opening may run on the main thread, so don't wait long for another
        // process.
        let timeout = try Int.fetchOne(db, sql: "PRAGMA busy_timeout") ?? 0
        try db.execute(sql: "PRAGMA busy_timeout = 100")
        defer { try? db.execute(sql: "PRAGMA busy_timeout = \(timeout)") }
        try db.execute(sql: "VACUUM")
        // The write-ahead log keeps the old pages until it is truncated.
        _ = try db.checkpoint(.truncate)
      }
    } catch {
      Logger.persistence.error("Compacting the database file failed: \(error)")
    }
  }

  static func copyConnections(
    from source: DatabasePool, to destination: DatabaseQueue
  ) throws(DatabaseError) {
    do {
      try source.read { try mirrorConnections(from: $0, to: destination) }
    } catch {
      Logger.persistence.error("Copying the connections into memory failed: \(error)")
      throw DatabaseError.operationFailed(operation: "copyConnections", underlying: error)
    }
  }

  /// Make the `server` rows in `mirror` match those in `db`. Updates rows in
  /// place, so a server that stays keeps its cached rows.
  ///
  /// The mirrored offline mode is always `recentlyBrowsed`: the other modes
  /// exempt a server's files from the storage budget. The file keeps the chosen
  /// one.
  private static func mirrorConnections(
    from db: GRDB.Database, to mirror: any DatabaseWriter
  ) throws {
    let connections = try ConnectionRecord.fetchAll(db)
    try mirror.write { db in
      try ConnectionRecord
        .filter(!connections.map(\.id).contains(Column("id")))
        .deleteAll(db)
      for var connection in connections {
        connection.offlineBrowsingMode = OfflineBrowsingMode.recentlyBrowsed.rawValue
        try connection.upsert(db)
      }
    }
  }

  // MARK: - Configuration

  /// Whether the cache lives in memory, with only configuration in the file.
  public var keepsCacheInMemory: Bool { configurationStore != nil }

  /// The offline mode in effect for a server whose stored mode is `stored`:
  /// `recentlyBrowsed` while the cache is in memory. The stored one applies
  /// again afterwards.
  public func effectiveOfflineBrowsingMode(_ stored: OfflineBrowsingMode) -> OfflineBrowsingMode {
    keepsCacheInMemory ? .recentlyBrowsed : stored
  }

  /// The database that holds the configuration tables: the file when the cache
  /// is kept in memory, otherwise the only database.
  var configuration: any DatabaseWriter { configurationStore ?? writer }

  /// Write the `server` table and, when the cache is kept in memory, bring the
  /// mirrored rows in line with the file. That includes servers another process
  /// added or removed: until this process writes the table, the cache rejects
  /// rows for a server it doesn't know.
  ///
  /// The in-memory write is nested in the file's transaction. The file's writer
  /// lock thereby gives both the same order of writes, and a failure of either
  /// rolls the file back. If only the file's commit fails, this throws with the
  /// mirrored rows ahead until the next write or launch.
  func writeConnections<T>(_ updates: (GRDB.Database) throws -> T) throws -> T {
    guard let configurationStore else { return try writer.write(updates) }
    return try configurationStore.write { db in
      let result = try updates(db)
      try Self.mirrorConnections(from: db, to: writer)
      return result
    }
  }
}
