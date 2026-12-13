import GRDB

/// Adds `pending_extra_headers` to `server`: a header edit not yet verified
/// in the server's keychain item.
///
/// Nullable, and `NULL` means none pending; an empty JSON list is a pending
/// edit that removes every header. Kept apart from `extra_headers`, where an
/// empty list means the headers are in the keychain.
enum V24_AddPendingExtraHeaders {
  static func run(_ db: GRDB.Database) throws {
    try db.alter(table: "server") { t in
      t.add(column: "pending_extra_headers", .text)
    }
  }
}
