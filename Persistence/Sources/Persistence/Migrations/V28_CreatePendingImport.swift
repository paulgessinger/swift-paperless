import GRDB

/// The import queue: `pending_import` holds one row per document to create,
/// `pending_import_file` its ordered source files.
///
/// Not cache: the files behind these rows exist nowhere else until the server
/// accepts them, so the tables are in no `tables` list and survive
/// `clearCache`. Both cascade: a file row goes with its import, an import with
/// its `server`.
///
/// `state`, `origin` and `error_kind` hold raw values of the enums on
/// `PendingImportRecord`. Timestamps are `timeIntervalSinceReferenceDate`
/// (REAL), like the other stamps. No FK from `document_id` or `duplicate_of`
/// to `document`: that row is cache and may be missing.
enum V28_CreatePendingImport {
  static func run(_ db: GRDB.Database) throws {
    try db.create(table: "pending_import", options: [.strict]) { t in
      t.primaryKey("id", .blob)
      t.column("server_id", .blob)
        .notNull()
        .references("server", onDelete: .cascade)
      t.column("state", .text).notNull()
      t.column("origin", .text).notNull()
      // Display name of the app a share came from, when the system gave one.
      t.column("source_app", .text)
      // Imports created together by one share or one multi-pick, in order.
      t.column("batch_id", .blob)
      t.column("batch_position", .integer).notNull().defaults(to: 0)
      // JSON: the editable metadata, with ids and the names they had.
      t.column("metadata", .text).notNull()
      t.column("created_at", .real).notNull()
      t.column("updated_at", .real).notNull()
      // Upload order within a server.
      t.column("queued_at", .real)
      t.column("upload_started_at", .real)
      // Stamped while a process is sending the body; a stale stamp on an
      // `uploading` row means that process is gone.
      t.column("heartbeat_at", .real)
      t.column("accepted_at", .real)
      t.column("finished_at", .real)
      // When the user saw the final state; NULL counts towards the badge.
      t.column("seen_at", .real)
      t.column("attempt_count", .integer).notNull().defaults(to: 0)
      // The filename of the last upload, to find its task by name.
      t.column("upload_filename", .text)
      t.column("task_uuid", .blob)
      t.column("document_id", .integer)
      t.column("duplicate_of", .integer)
      t.column("error_kind", .text)
      t.column("error_message", .text)
      t.column("error_status", .integer)
      // Unused.
      t.column("server_reached", .integer)
    }
    try db.create(
      index: "idx_pending_import_server_state", on: "pending_import",
      columns: ["server_id", "state"])
    try db.create(index: "idx_pending_import_batch", on: "pending_import", columns: ["batch_id"])

    try db.create(table: "pending_import_file", options: [.strict]) { t in
      t.primaryKey("id", .blob)
      t.column("import_id", .blob)
        .notNull()
        .references("pending_import", onDelete: .cascade)
      t.column("position", .integer).notNull()
      t.column("original_filename", .text).notNull()
      // Name of the copy inside the import's directory.
      t.column("stored_name", .text).notNull()
      t.column("byte_size", .integer).notNull()
      t.column("page_count", .integer)
      // Uniform type identifier.
      t.column("type", .text).notNull()
    }
    try db.create(
      index: "idx_pending_import_file_import", on: "pending_import_file",
      columns: ["import_id", "position"])
  }
}
