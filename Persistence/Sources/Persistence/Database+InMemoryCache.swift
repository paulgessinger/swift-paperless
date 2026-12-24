import Foundation
import GRDB
import os

/// Keeping the cache in memory: the file holds the servers and their settings,
/// and a second, in-memory database with the same schema holds everything
/// cached from the servers.
///
/// Cache tables use the in-memory ``Database/writer``. The configuration tables
/// (`server`, `default_upload_tag`, `field_selection`) are read, observed and
/// written through ``Database/configuration``. `server` is also mirrored into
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
      try pool.vacuum()
      // The write-ahead log keeps the old pages until it is truncated.
      try pool.writeWithoutTransaction { db in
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
      let connections = try source.read { try ConnectionRecord.fetchAll($0) }
      try destination.write { db in
        for connection in connections { try connection.insert(db) }
      }
    } catch {
      Logger.persistence.error("Copying the connections into memory failed: \(error)")
      throw DatabaseError.operationFailed(operation: "copyConnections", underlying: error)
    }
  }

  // MARK: - Configuration

  /// The database that holds the configuration tables: the file when the cache
  /// is kept in memory, otherwise the only database.
  var configuration: any DatabaseWriter { configurationStore ?? writer }

  /// Write the `server` table: to the file and, when the cache is kept in
  /// memory, to the mirrored rows as well. `updates` then runs once on each, so
  /// it must only touch the database it is given.
  ///
  /// The in-memory write is nested in the file's transaction. The file's writer
  /// lock thereby gives both the same order of writes, and a failure of either
  /// update rolls the file back. If only the file's commit fails, this throws
  /// with the mirrored rows ahead until the next launch.
  func writeConnections<T>(_ updates: (GRDB.Database) throws -> T) throws -> T {
    guard let configurationStore else { return try writer.write(updates) }
    return try configurationStore.write { db in
      let result = try updates(db)
      _ = try writer.write(updates)
      return result
    }
  }
}
