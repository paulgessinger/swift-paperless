import GRDB

/// Shortens the stored query keys from 64 hex digits to the first 16, which is
/// what ``QueryKey`` derives for the same query, so cached lists stay valid.
///
/// Every `query_order` row holds the key, as do two of its indexes.
enum V26_ShortenQueryKey {
  static func run(_ db: GRDB.Database) throws {
    for table in ["query_order", "query_meta", "query_sync_error"] {
      // The length leaves a key that isn't a hash alone.
      try db.execute(
        sql: "UPDATE \(table) SET query_key = substr(query_key, 1, 16) WHERE length(query_key) = 64"
      )
    }
  }
}
