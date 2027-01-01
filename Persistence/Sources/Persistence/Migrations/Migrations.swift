import Foundation
import GRDB

/// Registers all GRDB migrations — schema and one-time data migrations —
/// for the swift-paperless database.
///
/// Migrations are forward-only and identified by stable string keys. The
/// migrator's internal `grdb_migrations` table tracks which identifiers
/// have been applied, so re-running the migrator on every `Database.init`
/// is a no-op once a migration has succeeded. Schema and data migrations
/// share the same tracking system per the GRDB convention.
///
/// ## Migrations must not depend on application types
///
/// A migration describes a *past* state of the database; the rest of the app
/// targets only the latest one. So a migration may never mention a record type,
/// a `databaseTableName`, a `Columns` constant, or a record's JSON coder — those
/// track the present, and the migration has to keep doing what it did the day it
/// shipped, forever. GRDB states the rule directly: *"migrations should talk to
/// the database, only to the database, and use the database language"*.
///
/// In practice that means **literal table names, literal column lists, literal
/// SQL**, and — for a data migration that writes rows — a frozen local copy of
/// whatever shape it writes (see `V2_ImportLegacyConnections`, which carries its
/// own `V1StoredUser` / `V1StoredHeader`).
///
/// This is not theoretical here. `V2` originally inserted through
/// `ConnectionRecord`; adding `sync_over_cellular` in `V9` made it name a column
/// that does not exist at V2 time, and the migration threw at launch for every
/// user upgrading from before it. Caught by tests, but it would have shipped as
/// an app that refuses to start.
///
/// ## Migrations should be backward compatible
///
/// An older build may open a database a newer one has migrated, such as after
/// going from TestFlight back to the App Store version or switching branches.
/// GRDB ignores the migrations the older build doesn't know, so it runs against
/// the newer schema. To keep that working:
///
/// - Only add tables, non-unique indexes and columns. Make a new column nullable
///   or give it a default.
/// - Give a foreign key to an existing table `ON DELETE CASCADE` or `SET NULL`.
///   The older build doesn't know the new rows, so its deletes would fail.
/// - Don't let writes to existing tables reach a SQL function or tokenizer the
///   older build doesn't register, through a trigger, index or cascade.
/// - Don't drop, rename or move tables, columns or JSON keys, tighten a
///   constraint, change a primary or unique key, or change what a stored value
///   means.
/// - Expect rows the older build wrote after the migration to lack the new data.
///   The migration counts as applied, so its backfill doesn't run again: current
///   code has to tolerate or repair such rows.
///
/// Tables with data that can't be fetched again (servers and their settings,
/// what is kept offline, pending uploads) must follow these rules. Cache tables
/// should; a migration that breaks them for older builds says so in its doc
/// comment, with the reason.
enum Migrations {
  /// Build a migrator parameterised by the legacy `UserDefaults` to read
  /// from during the v2 connection import.
  ///
  /// - Parameter legacyConnectionsUserDefaults: app-group `UserDefaults` for
  ///   production callers, an injected suite for importer tests, or `nil`
  ///   for in-memory test seams that have no legacy data to import.
  static func migrator(legacyConnectionsUserDefaults: UserDefaults?) -> DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("v1_create_server") { db in
      try V1_CreateServer.run(db)
    }

    // UserDefaults is documented as thread-safe but is not formally marked
    // Sendable. nonisolated(unsafe) captures it into the @Sendable migration
    // closure; the closure only ever passes it to UserDefaults.object(forKey:)
    // which is safe.
    nonisolated(unsafe) let userDefaults = legacyConnectionsUserDefaults
    migrator.registerMigration(V2_ImportLegacyConnections.identifier) { db in
      try V2_ImportLegacyConnections.run(db, userDefaults: userDefaults)
    }

    migrator.registerMigration("v3_create_element_cache") { db in
      try V3_CreateElementCache.run(db)
    }

    migrator.registerMigration("v4_create_document_cache") { db in
      try V4_CreateDocumentCache.run(db)
    }

    migrator.registerMigration("v5_create_document_detail_cache") { db in
      try V5_CreateDocumentDetailCache.run(db)
    }

    migrator.registerMigration("v6_drop_projection_and_query_order_fk") { db in
      try V6_DropProjectionAndQueryOrderFK.run(db)
    }

    migrator.registerMigration("v7_create_query_sync_error") { db in
      try V7_CreateQuerySyncError.run(db)
    }

    migrator.registerMigration("v8_add_sync_over_cellular") { db in
      try V8_AddSyncOverCellular.run(db)
    }

    migrator.registerMigration("v9_promote_document_query_columns") { db in
      try V9_PromoteDocumentQueryColumns.run(db)
    }

    migrator.registerMigration("v10_add_query_viewed_at") { db in
      try V10_AddQueryViewedAt.run(db)
    }

    migrator.registerMigration("v11_track_query_order_staleness") { db in
      try V11_TrackQueryOrderStaleness.run(db)
    }

    migrator.registerMigration("v12_promote_document_modified") { db in
      try V12_PromoteDocumentModified.run(db)
    }

    migrator.registerMigration("v13_track_file_metadata_document_modified") { db in
      try V13_TrackFileMetadataDocumentModified.run(db)
    }

    migrator.registerMigration("v14_persist_sync_freshness") { db in
      try V14_PersistSyncFreshness.run(db)
    }

    migrator.registerMigration("v15_single_freshness_stamp") { db in
      try V15_SingleFreshnessStamp.run(db)
    }

    migrator.registerMigration("v16_create_sync_run") { db in
      try V16_CreateSyncRun.run(db)
    }

    migrator.registerMigration("v17_create_file") { db in
      try V17_CreateFile.run(db)
    }

    migrator.registerMigration("v18_add_server_versions") { db in
      try V18_AddServerVersions.run(db)
    }

    migrator.registerMigration("v19_create_kept_offline") { db in
      try V19_CreateKeptOffline.run(db)
    }

    migrator.registerMigration("v20_keep_saved_views_offline") { db in
      try V20_KeepSavedViewsOffline.run(db)
    }

    migrator.registerMigration("v21_create_default_upload_tag") { db in
      try V21_CreateDefaultUploadTag.run(db)
    }

    migrator.registerMigration("v22_add_server_auth_method") { db in
      try V22_AddServerAuthMethod.run(db)
    }

    migrator.registerMigration("v23_create_field_selection") { db in
      try V23_CreateFieldSelection.run(db)
    }

    migrator.registerMigration("v24_create_text_index") { db in
      try V24_CreateTextIndex.run(db)
    }

    migrator.registerMigration("v25_promote_document_filter_columns") { db in
      try V25_PromoteDocumentFilterColumns.run(db)
    }

    migrator.registerMigration("v26_shorten_query_key") { db in
      try V26_ShortenQueryKey.run(db)
    }

    migrator.registerMigration("v27_add_attributes_compared_at") { db in
      try V27_AddAttributesComparedAt.run(db)
    }

    migrator.registerMigration("v28_create_pending_import") { db in
      try V28_CreatePendingImport.run(db)
    }

    migrator.registerMigration("v29_add_import_upload_reduced") { db in
      try V29_AddImportUploadReduced.run(db)
    }

    return migrator
  }
}
