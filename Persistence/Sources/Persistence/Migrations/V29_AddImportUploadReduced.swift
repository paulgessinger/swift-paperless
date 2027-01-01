import GRDB

/// Adds `upload_reduced` to `pending_import`: whether the last upload sent the
/// smaller copies of the images. `NULL` until there was one.
enum V29_AddImportUploadReduced {
  static func run(_ db: GRDB.Database) throws {
    try db.alter(table: "pending_import") { t in
      t.add(column: "upload_reduced", .integer)
    }
  }
}
