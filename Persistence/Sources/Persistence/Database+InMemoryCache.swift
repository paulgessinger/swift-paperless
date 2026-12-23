import Foundation
import GRDB
import os

/// Keeping the cache in memory: the file holds the servers and their settings,
/// and a second, in-memory database with the same schema holds a copy of those
/// plus everything cached from the servers.
///
/// All reads, writes and observations of cache tables use the in-memory
/// ``Database/writer``. Only the configuration tables (`server`,
/// `default_upload_tag`, `field_selection`) are written to both, through
/// ``Database/writeConfiguration(_:)`` and its async form; any other write is
/// gone when the process ends.
extension Database {
  // MARK: - Opening

  /// Rows that are not cache but have no use without it, or describe it: the
  /// documents and views kept offline, and the sync log.
  static let dependentTables = ["kept_offline", "kept_offline_view", "sync_run"]

  /// Remove from the file everything but the configuration tables. Throws if
  /// the rows cannot be deleted. Shrinking the file afterwards is best effort
  /// and is tried again on the next open, as another process may be using it.
  ///
  /// `pool` has `secure_delete` on, so the deleted rows are overwritten.
  static func removeCachedData(from pool: DatabasePool) throws(DatabaseError) {
    do {
      let tables = cacheTables + dependentTables
      let holdsRows = try pool.read { db in
        try tables.contains { table in
          try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(table))") ?? false
        }
      }
      if holdsRows {
        try pool.write { db in
          try deleteCachedRows(db)
          for table in dependentTables {
            try db.execute(sql: "DELETE FROM \(table)")
          }
        }
        Logger.persistence.notice("Removed the cached data from the database file")
      }
    } catch {
      Logger.persistence.error("Removing the cached data from the file failed: \(error)")
      throw DatabaseError.operationFailed(operation: "removeCachedData", underlying: error)
    }

    do {
      // Free pages can hold rows deleted before `secure_delete` was on.
      let freePages = try pool.read { db in
        try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
      }
      if freePages > 0 {
        try pool.vacuum()
      }
      // The write-ahead log keeps the old pages until it is truncated.
      try pool.writeWithoutTransaction { db in
        _ = try db.checkpoint(.truncate)
      }
    } catch {
      Logger.persistence.error("Compacting the database file failed: \(error)")
    }
  }

  static func copyConfiguration(
    from source: DatabasePool, to destination: DatabaseQueue
  ) throws(DatabaseError) {
    do {
      let (servers, uploadTags, fieldSelections) = try source.read { db in
        (
          try ConnectionRecord.fetchAll(db),
          try DefaultUploadTagRecord.fetchAll(db),
          try FieldSelectionRecord.fetchAll(db)
        )
      }
      try destination.write { db in
        for record in servers { try record.insert(db) }
        for record in uploadTags { try record.insert(db) }
        for record in fieldSelections { try record.insert(db) }
      }
    } catch {
      Logger.persistence.error("Copying the configuration into memory failed: \(error)")
      throw DatabaseError.operationFailed(operation: "copyConfiguration", underlying: error)
    }
  }

  // MARK: - Writing

  /// Write a configuration table: to the file and, when the cache is kept in
  /// memory, to the in-memory copy as well. `updates` then runs once on each,
  /// so it must only touch the database it is given and configuration tables.
  /// Returns the result from ``writer``.
  ///
  /// The in-memory write is nested in the file's transaction. The file's writer
  /// lock thereby gives both the same order of writes, and a failure of either
  /// update rolls the file back. If only the file's commit fails, this throws
  /// with the in-memory copy ahead until the next launch.
  func writeConfiguration<T>(_ updates: (GRDB.Database) throws -> T) throws -> T {
    guard let configurationStore else { return try writer.write(updates) }
    return try configurationStore.write { db in
      _ = try updates(db)
      return try writer.write(updates)
    }
  }

  /// ``writeConfiguration(_:)`` for the async accessors.
  func writeConfigurationAsync<T: Sendable>(
    _ updates: @escaping @Sendable (GRDB.Database) throws -> T
  ) async throws -> T {
    guard let configurationStore else { return try await writer.write(updates) }
    return try await configurationStore.write { [writer] db in
      _ = try updates(db)
      return try writer.write(updates)
    }
  }
}
