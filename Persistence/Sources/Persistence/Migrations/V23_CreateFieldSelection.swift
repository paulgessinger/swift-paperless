import GRDB

/// The document fields picked for display, one row per `(server, surface)`,
/// where a surface is a screen that shows them, such as `detail` for the
/// document detail view (AppShared's `FieldSurface`). `fields` is a JSON array of
/// field keys in display order. No row means the surface's default; an empty
/// array means every field is hidden.
///
/// Configuration, not cache: like `default_upload_tag` it survives `clearCache`
/// and is cascade-deleted with its `server`. Keys can name custom fields the
/// cache doesn't have.
enum V23_CreateFieldSelection {
  static func run(_ db: GRDB.Database) throws {
    try db.create(table: "field_selection", options: [.strict]) { t in
      t.column("server_id", .blob)
        .notNull()
        .references("server", onDelete: .cascade)
      t.column("surface", .text).notNull()
      t.column("fields", .text).notNull()
      t.primaryKey(["server_id", "surface"])
    }
  }
}
