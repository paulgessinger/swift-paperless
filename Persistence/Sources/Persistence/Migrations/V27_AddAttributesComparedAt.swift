import GRDB

/// Adds `attributes_compared_at` to `server_sync_state`: when the document
/// sweep last compared every cached document with the server's attributes.
/// `NULL` until the first comparison completes, so that one is due at once.
enum V27_AddAttributesComparedAt {
  static func run(_ db: GRDB.Database) throws {
    try db.alter(table: "server_sync_state") { t in
      t.add(column: "attributes_compared_at", .real)
    }
  }
}
