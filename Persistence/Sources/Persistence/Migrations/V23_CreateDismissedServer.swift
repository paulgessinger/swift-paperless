import GRDB

/// Servers the user removed from this device, so keychain sync doesn't add
/// them back from the user's other devices.
///
/// Keyed by the normalised URL (`ServerAddress.normalized`) and username,
/// the way servers are matched across devices. Device-local by nature, and
/// not tied to a `server` row: the row is gone by the time one is written.
enum V23_CreateDismissedServer {
  static func run(_ db: GRDB.Database) throws {
    try db.create(table: "dismissed_server", options: [.strict]) { t in
      t.column("url", .text).notNull()
      t.column("username", .text).notNull()
      t.column("dismissed_at", .real).notNull()
      t.primaryKey(["url", "username"])
    }
  }
}
