import Common
import Foundation
import GRDB
import os

/// Servers removed from this device, and the keychain-discovery insert that
/// respects them.
///
/// Blocking, like the rest of the `server` table's accessors: these run in
/// the keychain pass and in Settings, a handful of rows each.
extension Database {
  /// Inserts a row for a server found in the synced keychain, unless this
  /// device dismissed it or already has a row with the same normalised URL
  /// and username. Both checks and the insert are one transaction, so a
  /// concurrent removal or sign-in can't slip in between.
  ///
  /// - Returns: whether the row was inserted.
  @discardableResult
  public func insertDiscoveredConnection(_ record: ConnectionRecord) throws(DatabaseError) -> Bool {
    try wrapping("insertDiscoveredConnection") {
      try writer.write { db in
        let url = ServerAddress.normalized(record.url)
        let username = record.user.username
        let dismissed =
          try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS(SELECT 1 FROM dismissed_server WHERE url = ? AND username = ?)",
            arguments: [url, username]) ?? false
        guard !dismissed else { return false }
        let existing = try ConnectionRecord.fetchAll(db).contains {
          ServerAddress.normalized($0.url) == url && $0.user.username == username
        }
        guard !existing else { return false }
        try record.insert(db)
        return true
      }
    }
  }

  /// Deletes the row, cascading its cache, and records the server as
  /// dismissed on this device, in one transaction.
  ///
  /// - Returns: whether a row was deleted.
  @discardableResult
  public func deleteConnectionDismissing(id: UUID) throws(DatabaseError) -> Bool {
    let deleted = try wrapping("deleteConnectionDismissing") {
      try writer.write { db in
        guard let record = try ConnectionRecord.fetchOne(db, key: id) else { return false }
        try db.execute(
          sql: """
            INSERT OR REPLACE INTO dismissed_server (url, username, dismissed_at)
            VALUES (?, ?, ?)
            """,
          arguments: [
            ServerAddress.normalized(record.url), record.user.username,
            Date().timeIntervalSince1970,
          ])
        return try ConnectionRecord.deleteOne(db, key: id)
      }
    }
    if deleted {
      deletionLog.drop(serverID: id)
    }
    return deleted
  }

  /// Forgets a dismissal, when the user signs in to the server again.
  public func clearDismissal(url: URL, username: String) throws(DatabaseError) {
    try wrapping("clearDismissal") {
      try writer.write { db in
        try db.execute(
          sql: "DELETE FROM dismissed_server WHERE url = ? AND username = ?",
          arguments: [ServerAddress.normalized(url), username])
      }
    }
  }

  /// Whether this device dismissed the server.
  public func isDismissed(url: URL, username: String) throws(DatabaseError) -> Bool {
    try wrapping("isDismissed") {
      try writer.read { db in
        try Bool.fetchOne(
          db,
          sql: "SELECT EXISTS(SELECT 1 FROM dismissed_server WHERE url = ? AND username = ?)",
          arguments: [ServerAddress.normalized(url), username]) ?? false
      }
    }
  }
}
