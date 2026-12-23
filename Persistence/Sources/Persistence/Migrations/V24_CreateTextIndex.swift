import GRDB

/// A full-text index over the stored document texts.
///
/// `text_fts` holds the terms; `text_index` maps each of its rowids to the
/// `file` row of the text it was built from. The foreign key cascades, and the
/// trigger takes the terms out with the mapping, so every path that drops a
/// `content` file row drops its entry too. `checksum` is the text's as
/// indexed, which tells a replaced text from an indexed one.
///
/// Contentless: the text stays in the `ContentStore` only. `contentless_delete`
/// removes an entry without its text and needs SQLite 3.43 (iOS 17.2). `detail=none`
/// records which texts hold a term, not where. The terms are the server's
/// (`swp_simple`, see ``SimpleSearchTokenizer``), and `text_fts_vocab` lists
/// them, so a search for a part of a term finds the terms that contain it.
///
/// Regenerable from the stored texts, so `clearCache` clears it through `file`.
enum V24_CreateTextIndex {
  static func run(_ db: GRDB.Database) throws {
    try db.create(table: "text_index", options: [.strict]) { t in
      // The rowid of the text's `text_fts` entry.
      t.column("id", .integer).primaryKey()
      t.column("server_id", .blob).notNull()
      t.column("version_id", .integer).notNull()
      // Only there to complete the key into `file`.
      t.column("kind", .text).notNull().defaults(to: "content")
        .check { $0 == "content" }
      t.column("checksum", .text)
      t.uniqueKey(["server_id", "version_id"])
      t.foreignKey(
        ["server_id", "version_id", "kind"], references: "file",
        columns: ["server_id", "version_id", "kind"], onDelete: .cascade)
    }

    try db.execute(
      sql: """
        CREATE VIRTUAL TABLE text_fts USING fts5(
          content,
          content='',
          contentless_delete=1,
          detail=none,
          tokenize='swp_simple'
        )
        """)
    try db.execute(sql: "CREATE VIRTUAL TABLE text_fts_vocab USING fts5vocab(text_fts, row)")

    try db.execute(
      sql: """
        CREATE TRIGGER text_index_after_delete AFTER DELETE ON text_index
        BEGIN
          DELETE FROM text_fts WHERE rowid = old.id;
        END
        """)
  }
}
