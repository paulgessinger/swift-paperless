import GRDB

/// Makes the document attributes that are filtered, sorted or compared on
/// readable in SQL without parsing `document.data`: single-valued ones as
/// columns of `document`, tags and custom field instances as tables keyed by
/// document.
///
/// Unlike `notes_count` (`V9`) and `modified` (`V12`), none of these replaces
/// its copy in `data`: `data` stays what is decoded, and the columns and tables
/// are derived from it on every write (see `DocumentRecord.encode(to:)`).
///
/// - `correspondent`, `document_type`, `storage_path`, `owner`: element ids, or
///   NULL.
/// - `created`, `added`: reference-date seconds, like `modified`.
/// - `page_count`.
/// - `document_tag`: one row per tag of a document.
/// - `document_custom_field`: one row per custom field instance. `value` has
///   the storage class SQLite gives the instance's JSON value: INTEGER for
///   integers and booleans (1 or 0), REAL for other numbers, TEXT for strings
///   (dates as ISO text, select option ids, monetary amounts), NULL for an
///   empty instance, and a document link list as its JSON text. That is what
///   `json_extract(entry, '$.value')` returns, so a comparison written against
///   the JSON gives the same result against the column. The server allows one
///   instance of a field per document; of repeated ones in `data` the first is
///   kept.
///
/// Both tables reference `document` with `ON DELETE CASCADE`, so deleting a
/// document or its server removes their rows.
enum V23_PromoteDocumentAttributes {
  /// Listed before `V4_CreateDocumentCache.tables` in a blanket clear, children
  /// before their parent.
  static let tables = ["document_tag", "document_custom_field"]

  static func run(_ db: GRDB.Database) throws {
    try db.alter(table: "document") { t in
      t.add(column: "correspondent", .integer)
      t.add(column: "document_type", .integer)
      t.add(column: "storage_path", .integer)
      t.add(column: "owner", .integer)
      t.add(column: "created", .real)
      t.add(column: "added", .real)
      t.add(column: "page_count", .integer)
    }

    // The primary key is the table (`WITHOUT ROWID`) and leads with the
    // document, so it serves "the tags of this document" and the cascade.
    try db.create(table: "document_tag", options: [.strict, .withoutRowID]) { t in
      t.column("server_id", .blob).notNull()
      t.column("document_id", .integer).notNull()
      t.column("tag_id", .integer).notNull()
      t.primaryKey(["server_id", "document_id", "tag_id"])
      t.foreignKey(
        ["server_id", "document_id"], references: "document",
        columns: ["server_id", "id"], onDelete: .cascade)
    }

    try db.create(table: "document_custom_field", options: [.strict, .withoutRowID]) { t in
      t.column("server_id", .blob).notNull()
      t.column("document_id", .integer).notNull()
      t.column("field_id", .integer).notNull()
      t.column("value", .any)
      t.primaryKey(["server_id", "document_id", "field_id"])
      t.foreignKey(
        ["server_id", "document_id"], references: "document",
        columns: ["server_id", "id"], onDelete: .cascade)
    }

    try db.execute(
      sql: """
        UPDATE document SET
          correspondent = json_extract(data, '$.correspondent'),
          document_type = json_extract(data, '$.documentType'),
          storage_path = json_extract(data, '$.storagePath'),
          owner = json_extract(data, '$.owner'),
          created = json_extract(data, '$.created'),
          added = json_extract(data, '$.added'),
          page_count = json_extract(data, '$.pageCount')
        """)
    try db.execute(
      sql: """
        INSERT OR IGNORE INTO document_tag (server_id, document_id, tag_id)
        SELECT d.server_id, d.id, t.value
        FROM document d, json_each(d.data, '$.tags') t
        """)
    try db.execute(
      sql: """
        INSERT OR IGNORE INTO document_custom_field (server_id, document_id, field_id, value)
        SELECT d.server_id, d.id, json_extract(e.value, '$.field'), json_extract(e.value, '$.value')
        FROM document d, json_each(d.data, '$.customFields') e
        """)

    // The three references a list is commonly filtered by, each followed by
    // `created`, the default sort: "documents of this server with X, newest
    // first" reads its first page off the index. `owner` has none: it takes
    // few distinct values, so an index on it would not narrow much.
    for column in ["correspondent", "document_type", "storage_path"] {
      try db.create(
        index: "idx_document_\(column)", on: "document",
        columns: ["server_id", column, "created"])
    }
    // The default sort without a reference filter, also when the filter is on
    // tags or custom fields and is checked per document against those tables.
    try db.create(
      index: "idx_document_created", on: "document", columns: ["server_id", "created"])

    // "Documents with tag X" and "documents with field X". Entries of an index
    // on a `WITHOUT ROWID` table end in its primary key, so both also give the
    // document id. The custom field value is left out: it can be a long text.
    try db.create(
      index: "idx_document_tag_tag", on: "document_tag", columns: ["server_id", "tag_id"])
    try db.create(
      index: "idx_document_custom_field_field", on: "document_custom_field",
      columns: ["server_id", "field_id"])
  }
}
