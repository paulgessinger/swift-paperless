import GRDB

/// Moves the values a document filter or sort reads out of `document.data`
/// into the schema: the single-valued ones into columns, the tags into
/// `document_tag`, the custom field values into `document_custom_field`.
///
/// Each value has one home afterwards. The columns and rows replace the
/// payload's copies, as `V9` did for `notes_count`, and the backfill takes the
/// keys out of the JSON. `data` keeps what no query reads: file names, MIME
/// type, versions and permissions.
///
/// - `created` is the document's calendar day, `YYYY-MM-DD`, as the server
///   holds it. The JSON held the instant of that day's midnight in the time
///   zone the device was in, which the backfill reads in the current one.
/// - `added` is reference-date seconds, like `modified` (`V12`).
/// - `owner_id` is `NULL` for a document without an owner.
/// - `position` in both tables is the entry's place in the server's list, so
///   a document reads back in the order it was stored with.
/// - `document_custom_field.value` is the value as JSON, so every value reads
///   back as stored; `value ->> '$'` is its SQL value. A document may list a
///   field twice, so the key is the position.
enum V25_PromoteDocumentFilterColumns {
  static func run(_ db: GRDB.Database) throws {
    try db.alter(table: "document") { t in
      t.add(column: "correspondent_id", .integer)
      t.add(column: "document_type_id", .integer)
      t.add(column: "storage_path_id", .integer)
      t.add(column: "owner_id", .integer)
      t.add(column: "created", .text).notNull().defaults(to: "")
      t.add(column: "added", .real)
      t.add(column: "page_count", .integer)
    }
    try db.execute(
      sql: """
        UPDATE document SET
          correspondent_id = json_extract(data, '$.correspondent'),
          document_type_id = json_extract(data, '$.documentType'),
          storage_path_id = json_extract(data, '$.storagePath'),
          owner_id = json_extract(data, '$.owner'),
          created = COALESCE(
            date(json_extract(data, '$.created') + 978307200, 'unixepoch', 'localtime'), ''),
          added = json_extract(data, '$.added'),
          page_count = json_extract(data, '$.pageCount')
        """)

    // Rowid tables: GRDB does not observe changes to WITHOUT ROWID tables.
    try db.create(table: "document_tag", options: [.strict]) { t in
      t.column("server_id", .blob).notNull()
      t.column("document_id", .integer).notNull()
      t.column("tag_id", .integer).notNull()
      t.column("position", .integer).notNull()
      t.primaryKey(["server_id", "document_id", "tag_id"])
      t.foreignKey(
        ["server_id", "document_id"], references: "document", columns: ["server_id", "id"],
        onDelete: .cascade)
    }
    // "Which documents have this tag": the primary key only serves the other
    // direction.
    try db.create(
      index: "idx_document_tag_tag", on: "document_tag",
      columns: ["server_id", "tag_id", "document_id"])
    try db.execute(
      sql: """
        INSERT OR IGNORE INTO document_tag (server_id, document_id, tag_id, position)
        SELECT d.server_id, d.id, tag.value, tag.key
        FROM document d, json_each(d.data, '$.tags') tag
        """)

    try db.create(table: "document_custom_field", options: [.strict]) { t in
      t.column("server_id", .blob).notNull()
      t.column("document_id", .integer).notNull()
      t.column("position", .integer).notNull()
      t.column("field_id", .integer).notNull()
      t.column("value", .text).notNull()
      t.primaryKey(["server_id", "document_id", "position"])
      t.foreignKey(
        ["server_id", "document_id"], references: "document", columns: ["server_id", "id"],
        onDelete: .cascade)
    }
    // "Which documents have this field".
    try db.create(
      index: "idx_document_custom_field_field", on: "document_custom_field",
      columns: ["server_id", "field_id", "document_id"])
    try db.execute(
      sql: """
        INSERT INTO document_custom_field (server_id, document_id, position, field_id, value)
        SELECT d.server_id, d.id, entry.key, json_extract(entry.value, '$.field'),
          COALESCE(entry.value -> '$.value', 'null')
        FROM document d, json_each(d.data, '$.customFields') entry
        WHERE json_extract(entry.value, '$.field') IS NOT NULL
        """)

    try db.execute(
      sql: """
        UPDATE document SET data = json_remove(
          data, '$.correspondent', '$.documentType', '$.storagePath', '$.owner',
          '$.created', '$.added', '$.pageCount', '$.tags', '$.customFields')
        """)
  }
}
