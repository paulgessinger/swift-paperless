import Foundation
import GRDB
import Testing

@testable import Persistence

@Suite("Database schema")
struct DatabaseSchemaTests {
  @Test("the server table has the expected columns after every migration")
  func serverTableColumns() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      let columns = try db.columns(in: "server")
      let names = Set(columns.map(\.name))
      #expect(
        names == [
          "id", "url", "friendly_name", "identity", "user", "extra_headers", "needs_auth",
          "offline_browsing_mode", "sync_over_cellular", "api_version", "backend_version",
          "auth_method",
        ])

      // Added by V8 on an existing table, so it needs a default for every row
      // that predates it.
      let cellular = try #require(columns.first(where: { $0.name == "sync_over_cellular" }))
      #expect(cellular.isNotNull)
      #expect(cellular.defaultValueSQL == "0")

      let needsAuth = try #require(columns.first(where: { $0.name == "needs_auth" }))
      #expect(needsAuth.isNotNull)
      // SQLite STRICT enforces declared types; GRDB reports them as upper-cased.
      #expect(needsAuth.type.uppercased() == "INTEGER")

      let id = try #require(columns.first(where: { $0.name == "id" }))
      #expect(id.primaryKeyIndex == 1)
      #expect(id.type.uppercased() == "BLOB")
    }
  }

  @Test("v21 keys default_upload_tag by server and tag")
  func v21CreatesDefaultUploadTag() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      #expect(Set(try db.columns(in: "default_upload_tag").map(\.name)) == ["server_id", "tag_id"])
      let primaryKey = try db.primaryKey("default_upload_tag")
      #expect(primaryKey.columns == ["server_id", "tag_id"])
    }
  }

  @Test("v6 drops the document projection columns and the query_order document FK")
  func v6DropsProjection() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      // V4 created projection_level / detail_fetched_at; V6 dropped them.
      let docColumns = Set(try db.columns(in: "document").map(\.name))
      #expect(!docColumns.contains("projection_level"))
      #expect(!docColumns.contains("detail_fetched_at"))
      // `notes_count` / `current_version_id` are V9's promotions out of `data`,
      // `modified` is V12's, the rest V23's.
      #expect(
        docColumns == [
          "server_id", "id", "title", "asn", "data", "notes_count", "current_version_id",
          "modified", "correspondent", "document_type", "storage_path", "owner", "created",
          "added", "page_count",
        ])

      // query_order no longer FK-references `document` (so it can hold skeletons);
      // its only remaining foreign key is to `server`.
      let fkTargets = Set(try db.foreignKeys(on: "query_order").map(\.destinationTable))
      #expect(fkTargets == ["server"])
    }
  }

  @Test("v7 creates the query_sync_error table with expected columns")
  func v7CreatesQuerySyncError() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      #expect(try db.tableExists("query_sync_error"))
      let columns = Set(try db.columns(in: "query_sync_error").map(\.name))
      #expect(columns == ["server_id", "query_key", "saved_view_name", "message", "failed_at"])

      // It cascades from `server` so removing a connection tears down its errors.
      let fkTargets = Set(try db.foreignKeys(on: "query_sync_error").map(\.destinationTable))
      #expect(fkTargets == ["server"])
    }
  }

  @Test("v16 creates the sync_run table with its indexes")
  func v16CreatesSyncRun() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      #expect(try db.tableExists("sync_run"))
      let columns = try db.columns(in: "sync_run")
      #expect(
        Set(columns.map(\.name)) == [
          "id", "run_id", "server_id", "trigger", "step", "started_at", "ended_at", "outcome",
          "message", "succeeded", "failed",
        ])
      // Task rows have no server; a step's outcome is unknown until it ends.
      let serverID = try #require(columns.first(where: { $0.name == "server_id" }))
      #expect(!serverID.isNotNull)
      let endedAt = try #require(columns.first(where: { $0.name == "ended_at" }))
      #expect(!endedAt.isNotNull)
      #expect(endedAt.type.uppercased() == "REAL")

      let fkTargets = Set(try db.foreignKeys(on: "sync_run").map(\.destinationTable))
      #expect(fkTargets == ["server"])

      let indexes = try db.indexes(on: "sync_run").map(\.columns)
      #expect(indexes.contains(["server_id", "started_at"]))
      #expect(indexes.contains(["run_id"]))
    }
  }

  @Test("v17 creates the file table with its key and indexes")
  func v17CreatesFile() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      #expect(try db.tableExists("file"))
      let columns = try db.columns(in: "file")
      #expect(
        Set(columns.map(\.name)) == [
          "server_id", "version_id", "kind", "document_id", "size", "modified", "checksum",
          "stored_at", "last_accessed_at",
        ])
      // Thumbnails carry no freshness stamp and are not access-tracked.
      let modified = try #require(columns.first(where: { $0.name == "modified" }))
      #expect(!modified.isNotNull)
      #expect(modified.type.uppercased() == "REAL")
      let accessed = try #require(columns.first(where: { $0.name == "last_accessed_at" }))
      #expect(!accessed.isNotNull)
      let size = try #require(columns.first(where: { $0.name == "size" }))
      #expect(size.isNotNull)
      #expect(size.type.uppercased() == "INTEGER")

      #expect(try db.primaryKey("file").columns == ["server_id", "version_id", "kind"])
      let fkTargets = Set(try db.foreignKeys(on: "file").map(\.destinationTable))
      #expect(fkTargets == ["server"])

      let indexes = try db.indexes(on: "file").map(\.columns)
      #expect(indexes.contains(["kind", "last_accessed_at"]))
      #expect(indexes.contains(["server_id", "document_id"]))
    }
  }

  @Test("v20 keys kept_offline by server, document and saved view, and lists the kept views")
  func v20KeepsSavedViewsOffline() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      let columns = try db.columns(in: "kept_offline")
      #expect(
        Set(columns.map(\.name)) == ["server_id", "document_id", "saved_view_id", "kept_at"])
      #expect(columns.allSatisfy { $0.isNotNull })
      #expect(
        try db.primaryKey("kept_offline").columns == ["server_id", "document_id", "saved_view_id"])
      #expect(Set(try db.foreignKeys(on: "kept_offline").map(\.destinationTable)) == ["server"])

      let viewColumns = try db.columns(in: "kept_offline_view")
      #expect(Set(viewColumns.map(\.name)) == ["server_id", "saved_view_id", "kept_at"])
      #expect(try db.primaryKey("kept_offline_view").columns == ["server_id", "saved_view_id"])
      #expect(
        Set(try db.foreignKeys(on: "kept_offline_view").map(\.destinationTable)) == ["server"])
    }
  }

  @Test("v20 keeps the documents kept before it, on their own")
  func v20CarriesKeptDocuments() throws {
    let server = UUID()
    let queue = try DatabaseQueue()
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    try migrator.migrate(queue, upTo: "v19_create_kept_offline")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0, 'recentlyBrowsed')
          """, arguments: [server])
      try db.execute(
        sql: "INSERT INTO kept_offline (server_id, document_id, kept_at) VALUES (?, 7, 12.5)",
        arguments: [server])
    }
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue)

    try queue.read { db in
      let rows = try KeptOfflineRecord.fetchAll(db)
      #expect(
        rows == [KeptOfflineRecord(serverId: server, documentId: 7, savedViewId: 0, keptAt: 12.5)])
    }
  }

  @Test("v10 adds a nullable viewed_at to query_meta")
  func v10AddsQueryViewedAt() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      let columns = try db.columns(in: "query_meta")

      // Added to an existing table with no backfill, so rows that predate it
      // must be allowed to carry nothing.
      let viewedAt = try #require(columns.first(where: { $0.name == "viewed_at" }))
      #expect(!viewedAt.isNotNull)
      #expect(viewedAt.type.uppercased() == "TEXT")
    }
  }

  @Test("v11 replaces order_stale with two counters and adds placed_modified")
  func v11TracksQueryOrderStaleness() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      let meta = try db.columns(in: "query_meta")
      #expect(
        Set(meta.map(\.name)) == [
          "server_id", "query_key", "total_count", "filled_at", "viewed_at",
          "order_generation", "order_basis",
        ])
      for name in ["order_generation", "order_basis"] {
        let column = try #require(meta.first(where: { $0.name == name }))
        #expect(column.isNotNull)
        #expect(column.defaultValueSQL == "0")
      }

      let placed = try #require(
        try db.columns(in: "query_order").first(where: { $0.name == "placed_modified" }))
      #expect(!placed.isNotNull)
      #expect(placed.type.uppercased() == "REAL")
    }
  }

  @Test("v11 keeps stale orders stale and places existing rows under their cached date")
  func v11CarriesStaleFlag() throws {
    let server = UUID()
    let queue = try DatabaseQueue()
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    try migrator.migrate(queue, upTo: "v10_add_query_viewed_at")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0, 'recentlyBrowsed')
          """, arguments: [server])
      try db.execute(
        sql: """
          INSERT INTO query_meta (server_id, query_key, order_stale)
          VALUES (?, 'stale', 1), (?, 'clean', 0)
          """, arguments: [server, server])
      // Document 1 is cached, document 2 is a skeleton.
      try db.execute(
        sql: """
          INSERT INTO document (server_id, id, title, data)
          VALUES (?, 1, 'A', '{"created":0,"modified":1234.5,"tags":[],"versions":[]}')
          """, arguments: [server])
      try db.execute(
        sql: """
          INSERT INTO query_order (server_id, query_key, position, remote_id)
          VALUES (?, 'clean', 0, 1), (?, 'clean', 1, 2)
          """, arguments: [server, server])
    }
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue)

    try queue.read { db in
      let stale = try Database.fetchQueryMeta(
        db, queryKey: QueryKey(sentinel: "stale"), serverID: server)
      let clean = try Database.fetchQueryMeta(
        db, queryKey: QueryKey(sentinel: "clean"), serverID: server)
      #expect(stale?.orderStale == true)
      #expect(clean?.orderStale == false)

      // Existing rows are placed under their cached document's date.
      let placed = try Double?.fetchAll(
        db, sql: "SELECT placed_modified FROM query_order ORDER BY position")
      #expect(placed == [1234.5, nil])
    }
  }

  @Test("v12 promotes document.modified to a column, backfilled from the blob")
  func v12PromotesDocumentModified() throws {
    let server = UUID()
    let queue = try DatabaseQueue()
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    try migrator.migrate(queue, upTo: "v11_track_query_order_staleness")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0, 'recentlyBrowsed')
          """, arguments: [server])
      try db.execute(
        sql: """
          INSERT INTO document (server_id, id, title, data) VALUES
            (?, 1, 'A', '{"created":0,"modified":1234.5,"tags":[],"versions":[]}'),
            (?, 2, 'B', '{"created":0,"tags":[],"versions":[]}')
          """, arguments: [server, server])
    }
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue)

    try queue.read { db in
      let column = try #require(
        try db.columns(in: "document").first(where: { $0.name == "modified" }))
      #expect(!column.isNotNull)
      #expect(column.type.uppercased() == "REAL")

      let modified = try Double?.fetchAll(db, sql: "SELECT modified FROM document ORDER BY id")
      #expect(modified == [1234.5, nil])
    }
  }

  @Test("v13 dates existing file metadata by its current document's modified")
  func v13BackfillsFileMetadataDocumentModified() throws {
    let server = UUID()
    let queue = try DatabaseQueue()
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    try migrator.migrate(queue, upTo: "v12_promote_document_modified")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0, 'recentlyBrowsed')
          """, arguments: [server])
      // Document 1's current version is 9; version 1 is an older one.
      try db.execute(
        sql: """
          INSERT INTO document (server_id, id, title, data, current_version_id, modified)
          VALUES (?, 1, 'A', '{}', 9, 1234.5)
          """, arguments: [server])
      try db.execute(
        sql: """
          INSERT INTO file_metadata (server_id, version_id, data)
          VALUES (?, 1, '{}'), (?, 9, '{}')
          """, arguments: [server, server])
    }
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue)

    try queue.read { db in
      let column = try #require(
        try db.columns(in: "file_metadata").first(where: { $0.name == "document_modified" }))
      #expect(!column.isNotNull)
      #expect(column.type.uppercased() == "REAL")

      let dates = try Double?.fetchAll(
        db, sql: "SELECT document_modified FROM file_metadata ORDER BY version_id")
      #expect(dates == [nil, 1234.5])
    }
  }

  @Test("v14 adds the freshness stamps as empty, keeping the existing sync state")
  func v14AddsSyncFreshnessColumns() throws {
    let server = UUID()
    let queue = try DatabaseQueue()
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    try migrator.migrate(queue, upTo: "v13_track_file_metadata_document_modified")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0, 'recentlyBrowsed')
          """, arguments: [server])
      try db.execute(
        sql: """
          INSERT INTO server_sync_state (server_id, delta_watermark, library_coverage_at)
          VALUES (?, 100.5, 200.5)
          """, arguments: [server])
    }
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue, upTo: "v14_persist_sync_freshness")

    try queue.read { db in
      let columns = try db.columns(in: "server_sync_state")
      for name in ["last_reconcile_at", "last_successful_sync_at"] {
        let column = try #require(columns.first(where: { $0.name == name }))
        #expect(!column.isNotNull)
        #expect(column.type.uppercased() == "REAL")
      }

      let row = try #require(
        try Row.fetchOne(
          db,
          sql: """
            SELECT delta_watermark, library_coverage_at, last_reconcile_at, last_successful_sync_at
            FROM server_sync_state
            """))
      #expect(row["delta_watermark"] as Double? == 100.5)
      #expect(row["library_coverage_at"] as Double? == 200.5)
      #expect(row["last_reconcile_at"] as Double? == nil)
      #expect(row["last_successful_sync_at"] as Double? == nil)
    }
  }

  @Test(
    "v15 renames last_reconcile_at to last_refreshed_at and drops last_successful_sync_at, keeping the values"
  )
  func v15SingleFreshnessStamp() throws {
    let server = UUID()
    let queue = try DatabaseQueue()
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    try migrator.migrate(queue, upTo: "v14_persist_sync_freshness")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0, 'recentlyBrowsed')
          """, arguments: [server])
      try db.execute(
        sql: """
          INSERT INTO server_sync_state
            (server_id, delta_watermark, library_coverage_at, last_reconcile_at, last_successful_sync_at)
          VALUES (?, 100.5, 200.5, 300.5, 400.5)
          """, arguments: [server])
    }
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue)

    try queue.read { db in
      let columns = try db.columns(in: "server_sync_state").map(\.name)
      #expect(!columns.contains("last_successful_sync_at"))
      #expect(!columns.contains("last_reconcile_at"))

      let row = try #require(
        try Row.fetchOne(
          db,
          sql: """
            SELECT delta_watermark, library_coverage_at, last_refreshed_at
            FROM server_sync_state
            """))
      #expect(row["delta_watermark"] as Double? == 100.5)
      #expect(row["library_coverage_at"] as Double? == 200.5)
      #expect(row["last_refreshed_at"] as Double? == 300.5)
    }
  }

  @Test("v18 adds nullable server versions and leaves existing rows unseeded")
  func v18AddServerVersions() throws {
    let server = UUID()
    let queue = try DatabaseQueue()
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    try migrator.migrate(queue, upTo: "v16_create_sync_run")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0, 'recentlyBrowsed')
          """, arguments: [server])
    }
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue)

    try queue.read { db in
      let row = try #require(
        try Row.fetchOne(db, sql: "SELECT api_version, backend_version FROM server"))
      #expect(row["api_version"] as Int? == nil)
      #expect(row["backend_version"] as String? == nil)
    }
  }

  @Test("v22 adds a nullable auth method and leaves existing rows without one")
  func v22AddServerAuthMethod() throws {
    let server = UUID()
    let queue = try DatabaseQueue()
    var migrator = Migrations.migrator(legacyConnectionsUserDefaults: nil)
    try migrator.migrate(queue, upTo: "v21_create_default_upload_tag")
    try queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO server (id, url, user, extra_headers, needs_auth, offline_browsing_mode)
          VALUES (?, 'https://example.com/api/', '{"id":1,"isSuperUser":true,"username":"a","groups":[]}', '[]', 0, 'recentlyBrowsed')
          """, arguments: [server])
    }
    migrator.eraseDatabaseOnSchemaChange = false
    try migrator.migrate(queue)

    try queue.write { db in
      let column = try #require(try db.columns(in: "server").first { $0.name == "auth_method" })
      #expect(!column.isNotNull)

      var record = try #require(try ConnectionRecord.fetchOne(db, key: server))
      #expect(record.authMethod == nil)
      record.authMethod = "sso"
      try record.update(db)
      #expect(try ConnectionRecord.fetchOne(db, key: server)?.authMethod == "sso")
    }
  }

  @Test("v23 adds the document attribute columns, tables and indexes")
  func v23PromotesDocumentAttributes() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      let columns = try db.columns(in: "document")
      let types = [
        "correspondent": "INTEGER", "document_type": "INTEGER", "storage_path": "INTEGER",
        "owner": "INTEGER", "created": "REAL", "added": "REAL", "page_count": "INTEGER",
      ]
      for (name, type) in types {
        let column = try #require(columns.first(where: { $0.name == name }))
        // Added to an existing table, and absent for most documents.
        #expect(!column.isNotNull)
        #expect(column.type.uppercased() == type)
      }
      let documentIndexes = try db.indexes(on: "document").map(\.columns)
      #expect(documentIndexes.contains(["server_id", "correspondent", "created"]))
      #expect(documentIndexes.contains(["server_id", "document_type", "created"]))
      #expect(documentIndexes.contains(["server_id", "storage_path", "created"]))
      #expect(documentIndexes.contains(["server_id", "created"]))

      #expect(
        try db.columns(in: "document_tag").map(\.name) == ["server_id", "document_id", "tag_id"])
      #expect(
        try db.primaryKey("document_tag").columns == ["server_id", "document_id", "tag_id"])
      #expect(try db.indexes(on: "document_tag").map(\.columns).contains(["server_id", "tag_id"]))

      let fieldColumns = try db.columns(in: "document_custom_field")
      #expect(fieldColumns.map(\.name) == ["server_id", "document_id", "field_id", "value"])
      let value = try #require(fieldColumns.first(where: { $0.name == "value" }))
      #expect(!value.isNotNull)
      #expect(value.type.uppercased() == "ANY")
      #expect(
        try db.primaryKey("document_custom_field").columns
          == ["server_id", "document_id", "field_id"])
      #expect(
        try db.indexes(on: "document_custom_field").map(\.columns)
          .contains(["server_id", "field_id"]))

      // Both follow their document, and through it the server.
      for table in ["document_tag", "document_custom_field"] {
        let foreignKey = try #require(try db.foreignKeys(on: table).first)
        #expect(foreignKey.destinationTable == "document")
        #expect(
          foreignKey.mapping.map(\.origin) == ["server_id", "document_id"]
            && foreignKey.mapping.map(\.destination) == ["server_id", "id"])
        let sql = try #require(
          try String.fetchOne(
            db, sql: "SELECT sql FROM sqlite_master WHERE name = ?", arguments: [table]))
        #expect(sql.contains("ON DELETE CASCADE"))
        #expect(sql.contains("WITHOUT ROWID"))
      }
    }
  }

  @Test("migrator tracks applied identifiers internally")
  func migratorTracksAppliedIdentifiers() throws {
    let database = try Database.inMemory()
    // GRDB maintains its own grdb_migrations table; both registered
    // migrations should appear after init.
    let applied = try database.writer.read { db in
      try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
    }
    #expect(applied.contains("v1_create_server"))
    #expect(applied.contains(V2_ImportLegacyConnections.identifier))
  }

  @Test("PRAGMA foreign_keys is on")
  func foreignKeysOn() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      let enabled = try Bool.fetchOne(db, sql: "PRAGMA foreign_keys") ?? false
      #expect(enabled)
    }
  }

  @Test("STRICT mode rejects wrong-typed values")
  func strictModeRejectsWrongTypes() throws {
    let database = try Database.inMemory()
    // `needs_auth` is INTEGER NOT NULL; inserting a TEXT should fail with
    // SQLITE_CONSTRAINT_DATATYPE under STRICT.
    #expect(throws: (any Error).self) {
      try database.writer.write { db in
        try db.execute(
          sql: """
            INSERT INTO server (id, url, user, needs_auth)
            VALUES (?, ?, ?, ?)
            """,
          arguments: [Data([0x00]), "https://example.com", "{}", "not-an-int"])
      }
    }
  }

  @Test("re-running migrations is idempotent")
  func reRunningMigrationsIsIdempotent() throws {
    let database = try Database.inMemory()
    // Initial migration already ran during init(). Running again must be a
    // no-op (the migrator tracks applied identifiers).
    try Migrations.migrator(legacyConnectionsUserDefaults: nil).migrate(database.writer)
    let serverExists = try database.writer.read { db in
      try db.tableExists("server")
    }
    #expect(serverExists)
  }

  @Test("v4 indexes document.asn for the ASN-scanner lookup")
  func v4IndexesDocumentAsn() throws {
    let database = try Database.inMemory()
    try database.writer.read { db in
      let indexed = try db.indexes(on: "document").contains { index in
        index.columns == ["server_id", "asn"]
      }
      #expect(indexed)
    }
  }
}
