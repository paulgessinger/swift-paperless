import Common
import Foundation
import GRDB
import os

/// Owns the single shared GRDB connection for the app process.
///
/// The on-disk SQLite file lives in the app-group container, at
/// ``AppGroup/Layout/database(in:)``,
/// so the main app and the Share Extension can both read it; on iOS the file
/// and its `-wal` / `-shm` sidecars are protected with
/// `.completeUntilFirstUserAuthentication` so BGTasks and the Share Extension
/// can open the DB on a locked device (after first unlock).
///
/// One ``Database`` per process. The shared ``DatabaseWriter`` is GRDB's
/// thread-safe entry point — wrap it in higher-level types (records, the
/// `ConnectionManager` cache) rather than handing the writer out widely.
public final class Database: Sendable {
  /// GRDB connection. `DatabasePool` for on-disk databases (WAL),
  /// `DatabaseQueue` for in-memory ones. Both conform to ``DatabaseWriter``.
  public let writer: any DatabaseWriter

  /// The on-disk database when the cache is kept in memory, `nil` otherwise.
  /// Holds only the configuration tables; see `Database+InMemoryCache`.
  let configurationStore: (any DatabaseWriter)?

  /// Whether opening this database found a schema mismatch and DEBUG-only
  /// `eraseDatabaseOnSchemaChange` (see `Migrations.migrator`) wiped and
  /// recreated it — e.g. the on-disk database has a migration applied that
  /// this build's migrator doesn't register (testing an older revision
  /// against a database a newer one already migrated further). Always
  /// `false` in a Release build, where that option is never enabled. Read
  /// once at launch so the app can tell a developer "this wasn't a bug"
  /// instead of leaving a silently-emptied database unexplained.
  public let didEraseForSchemaChangeAtLaunch: Bool

  /// Recently deleted documents, which list writes leave out — see
  /// ``QueryWriteBasis``.
  let deletionLog = DocumentDeletionLog()

  // MARK: - Init

  /// Production initializer. Opens (or creates) the app-group SQLite file.
  ///
  /// - Parameter keepsCacheInMemory: see ``init(path:legacyConnectionsUserDefaults:observesSuspensionNotifications:keepsCacheInMemory:)``.
  public convenience init(
    appGroupIdentifier: String = AppGroup.identifier, keepsCacheInMemory: Bool = false
  ) throws {
    guard let container = AppGroup.container(identifier: appGroupIdentifier) else {
      throw DatabaseError.appGroupUnavailable(identifier: appGroupIdentifier)
    }
    let url = AppGroup.Layout.database(in: container)
    try Self.createDirectory(url.deletingLastPathComponent())
    try self.init(
      path: url,
      legacyConnectionsUserDefaults: UserDefaults(suiteName: appGroupIdentifier),
      observesSuspensionNotifications: true,
      keepsCacheInMemory: keepsCacheInMemory)
  }

  /// Test seam: explicit on-disk path.
  ///
  /// - Parameter legacyConnectionsUserDefaults: `UserDefaults` to read the
  ///   pre-Stage-5 `[UUID: StoredConnection]` payload from during the v2
  ///   import migration. Pass `nil` (the default) when no legacy data is in
  ///   play; the production convenience initializer threads through the
  ///   app-group suite.
  /// - Parameter observesSuspensionNotifications: whether this connection
  ///   reacts to ``Database/suspend()``. Production only: the notifications
  ///   are process-wide, so `true` in a test would suspend the databases of
  ///   the suites running alongside it.
  /// - Parameter keepsCacheInMemory: keep only the servers and their settings
  ///   in the file, and everything cached from a server in memory. Opening
  ///   deletes the rows the file had cached, and throws if it cannot. Clearing
  ///   the bytes they leave in the file is best effort: if another process is
  ///   using the file, they can remain until a later open.
  public init(
    path: URL,
    legacyConnectionsUserDefaults: UserDefaults? = nil,
    observesSuspensionNotifications: Bool = false,
    keepsCacheInMemory: Bool = false
  ) throws {
    let directory = path.deletingLastPathComponent()
    try Self.createDirectory(directory)

    var config = Configuration()
    config.label = "swift-paperless.persistence"
    // What makes ``Database/suspend()`` reach this connection — see
    // `Database+Suspension`.
    config.observesSuspensionNotifications = observesSuspensionNotifications
    config.prepareDatabase { db in
      // First, so that the statements below wait for a lock too: another
      // connection holds one while it closes the file.
      try db.execute(sql: "PRAGMA busy_timeout = 5000;")
      try db.execute(sql: "PRAGMA journal_mode = WAL;")
      try db.execute(sql: "PRAGMA synchronous = NORMAL;")
      try db.execute(sql: "PRAGMA foreign_keys = ON;")
      if keepsCacheInMemory {
        // Deleted rows are overwritten, not just unlinked from their page.
        try db.execute(sql: "PRAGMA secure_delete = ON;")
      }
      db.add(tokenizer: SimpleSearchTokenizer.self)
      db.add(function: SimpleSearchAnalyzer.termMatch)
    }

    let pool: DatabasePool
    do {
      pool = try DatabasePool(path: path.path, configuration: config)
    } catch {
      throw DatabaseError.openFailed(path: path.path, underlying: error)
    }

    // The directory and the database file are what these calls actually set.
    // On a first launch the -wal / -shm sidecars don't exist yet (WAL creates
    // them on the first transaction), so those two calls no-op — they only
    // bite when reopening a database whose files are already on disk. The
    // sidecars are still covered: iOS's default protection class for files in
    // an app container is the completeUntilFirstUserAuthentication we want, so
    // the guarantee holds by default rather than because of this code.
    Self.applyFileProtection(directory)
    for file in Self.files(of: path) {
      Self.applyFileProtection(file)
    }

    let migrator = Migrations.migrator(legacyConnectionsUserDefaults: legacyConnectionsUserDefaults)
    #if DEBUG
      // Predicts what `eraseDatabaseOnSchemaChange` (enabled below in
      // `Migrations.migrator`) is about to do, so it can be surfaced instead
      // of just silently emptying the database. `hasSchemaChanges` is GRDB's
      // own detector for the same condition — see its doc comment.
      didEraseForSchemaChangeAtLaunch = (try? pool.read(migrator.hasSchemaChanges)) ?? false
    #else
      didEraseForSchemaChangeAtLaunch = false
    #endif

    do {
      try migrator.migrate(pool)
    } catch {
      throw DatabaseError.migrationFailed(underlying: error)
    }

    if keepsCacheInMemory {
      try Self.removeCachedData(from: pool)
      let memory = try Self.openInMemory(legacyConnectionsUserDefaults: nil)
      try Self.copyConnections(from: pool, to: memory)
      writer = memory
      configurationStore = pool
    } else {
      writer = pool
      configurationStore = nil
    }
  }

  /// In-memory test seam. Uses `DatabaseQueue` because `DatabasePool` requires
  /// a real on-disk file (it relies on WAL).
  ///
  /// - Parameter legacyConnectionsUserDefaults: optional `UserDefaults`
  ///   for the v2 import migration. Default `nil` skips the import — the
  ///   common case for schema / record unit tests.
  public static func inMemory(
    legacyConnectionsUserDefaults: UserDefaults? = nil
  ) throws -> Database {
    Database(
      writer: try openInMemory(legacyConnectionsUserDefaults: legacyConnectionsUserDefaults))
  }

  private static func openInMemory(
    legacyConnectionsUserDefaults: UserDefaults?
  ) throws -> DatabaseQueue {
    var config = Configuration()
    config.label = "swift-paperless.persistence.inMemory"
    config.prepareDatabase { db in
      try db.execute(sql: "PRAGMA foreign_keys = ON;")
      // A large sort would otherwise spill to a temporary file.
      try db.execute(sql: "PRAGMA temp_store = MEMORY;")
      db.add(tokenizer: SimpleSearchTokenizer.self)
      db.add(function: SimpleSearchAnalyzer.termMatch)
    }
    let queue: DatabaseQueue
    do {
      queue = try DatabaseQueue(configuration: config)
    } catch {
      throw DatabaseError.openFailed(path: ":memory:", underlying: error)
    }
    do {
      try Migrations.migrator(legacyConnectionsUserDefaults: legacyConnectionsUserDefaults)
        .migrate(queue)
    } catch {
      throw DatabaseError.migrationFailed(underlying: error)
    }
    return queue
  }

  /// Private init used only by ``inMemory()``.
  private init(writer: any DatabaseWriter) {
    self.writer = writer
    configurationStore = nil
    didEraseForSchemaChangeAtLaunch = false
  }

  // MARK: - Destructive maintenance

  /// Delete the on-disk SQLite file and its WAL/SHM sidecars for the given
  /// app group. Intended for the corruption-recovery UI: after a failed
  /// bootstrap, the user can opt in to wiping the local database so the next
  /// bootstrap starts from a clean slate (and re-runs all migrations,
  /// including the v2 import from the app-group `UserDefaults` safety net).
  ///
  /// Callers must not hold a live ``Database`` instance against the same
  /// path when invoking this — there should be no open `DatabasePool` for
  /// the file being deleted.
  public static func wipe(appGroupIdentifier: String = AppGroup.identifier) throws {
    guard let container = AppGroup.container(identifier: appGroupIdentifier) else {
      throw DatabaseError.appGroupUnavailable(identifier: appGroupIdentifier)
    }
    let base = AppGroup.Layout.database(in: container)
    for file in files(of: base) where FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
    Logger.persistence.notice("Wiped local database at \(base.path, privacy: .public)")
  }

  // MARK: - Disk usage

  /// The SQLite file this database persists to, or `nil` for one with none.
  public var fileURL: URL? {
    (configuration as? DatabasePool).map { URL(fileURLWithPath: $0.path) }
  }

  /// Space the database takes on disk — the main file *and* its `-wal` /
  /// `-shm` sidecars, since in WAL mode recent writes live in the `-wal` until
  /// a checkpoint folds them back, and it can run to megabytes after a fill.
  ///
  /// A handful of `stat` calls, but still file-system I/O: keep it off the
  /// main actor. Zero for a database without a file.
  ///
  /// One figure for every server: the file is shared, and SQLite can't say
  /// which pages belong to whose rows. Per-server detail is a row count, which
  /// the cache observations already provide.
  public func diskUsage() -> DiskUsage {
    guard let fileURL else { return .zero }
    return DiskUsage.measure(Self.files(of: fileURL))
  }

  // MARK: - Filesystem helpers

  /// The database file followed by its WAL-mode sidecars.
  ///
  /// SQLite appends `-wal` / `-shm` to the *whole* filename, so the sidecars of
  /// `swift-paperless.sqlite` are `swift-paperless.sqlite-wal` and
  /// `…-shm`. Built by appending to the last path component rather than by
  /// swapping the extension: production always ends in `.sqlite`, but the
  /// `init(path:)` test seam takes any path, and a `cache.db` there has
  /// `cache.db-wal`, not `cache.sqlite-wal`.
  private static func files(of base: URL) -> [URL] {
    let directory = base.deletingLastPathComponent()
    let name = base.lastPathComponent
    return ["", "-wal", "-shm"].map { directory.appendingPathComponent(name + $0) }
  }

  private static func createDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    applyFileProtection(url)
    excludeFromBackup(url)
  }

  /// The database is a cache of server data, so device backups skip it. Set on
  /// the directory so the `-wal` / `-shm` sidecars are covered too.
  private static func excludeFromBackup(_ url: URL) {
    var url = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    do {
      try url.setResourceValues(values)
    } catch {
      Logger.persistence.error(
        "Could not exclude \(url.path, privacy: .public) from backup: \(error)")
    }
  }

  private static func applyFileProtection(_ url: URL) {
    #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS) || targetEnvironment(macCatalyst)
      guard FileManager.default.fileExists(atPath: url.path) else { return }
      do {
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
          ofItemAtPath: url.path)
      } catch {
        Logger.persistence.debug(
          "Could not set file protection on \(url.path, privacy: .public): \(error)"
        )
      }
    #endif
  }
}

public enum DatabaseError: Error {
  case appGroupUnavailable(identifier: String)
  case openFailed(path: String, underlying: Error)
  case migrationFailed(underlying: Error)
  /// A read or write against an open database failed. `operation` names the
  /// call site (not user-facing) so a log or bug report says which one.
  case operationFailed(operation: String, underlying: Error)
}

extension Database {
  /// Run a GRDB access, re-wrapping whatever it throws as a ``DatabaseError``
  /// so callers outside this package can present it without importing GRDB.
  ///
  /// The `throws(DatabaseError)` is what lets accessors declare the same, and
  /// *within an accessor that declares it* a direct `try writer.read { }` then
  /// fails to compile — it throws an untyped error. The compiler enforces
  /// nothing on an accessor that stays untyped-`throws`, so the typed signature
  /// is the part to keep: drop it and raw `GRDB.DatabaseError`s escape the
  /// package again.
  ///
  /// Used by the `server`-table accessors, the only blocking ones left (see the
  /// rule in `Database+Connections`), and by `Database.seeded`, which composes
  /// the cache tables' `static` query bodies into one in-package transaction.
  /// Every cache-table accessor uses ``wrappingAsync(_:_:)``.
  func wrapping<T>(_ operation: String, _ body: () throws -> T) throws(DatabaseError) -> T {
    do {
      return try body()
    } catch let error as DatabaseError {
      throw error
    } catch {
      Logger.persistence.error(
        "Database operation '\(operation, privacy: .public)' failed: \(error)")
      throw DatabaseError.operationFailed(operation: operation, underlying: error)
    }
  }

  /// ``wrapping(_:_:)`` for the cache-table accessors — same re-wrapping, with
  /// one deliberate hole: `CancellationError` passes through untouched.
  ///
  /// GRDB's `async` `read` / `write` throw `CancellationError` when the
  /// surrounding task is cancelled, and callers discriminate on exactly that
  /// (`catch is CancellationError`) to tell *"we were told to stop"* from
  /// *"the write failed"* — a cancelled library fill must not be recorded as a
  /// per-view sync error. Rewrapping it as ``DatabaseError/operationFailed``
  /// would erase that distinction, and `throws(DatabaseError)` cannot express
  /// "or a cancellation", which is why the cache tables' accessors are
  /// untyped-`throws` while the `server` table's keep the typed signature.
  ///
  /// A write aborted by ``suspend()`` goes through the same hole, for the same
  /// reason.
  func wrappingAsync<T>(
    _ operation: String, _ body: () async throws -> T
  ) async throws -> T {
    do {
      return try await body()
    } catch let error as DatabaseError {
      throw error
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as GRDB.DatabaseError where error.isInterruptionError {
      // Suspended mid-write: GRDB rolled the transaction back, so this is
      // "we were told to stop", not a write that failed. Reporting it as a
      // cancellation keeps a sync interrupted by backgrounding from being
      // recorded as a per-view sync error. Only cache fills are at stake.
      Logger.persistence.debug(
        "Database operation '\(operation, privacy: .public)' aborted: database is suspended")
      throw CancellationError()
    } catch {
      Logger.persistence.error(
        "Database operation '\(operation, privacy: .public)' failed: \(error)")
      throw DatabaseError.operationFailed(operation: operation, underlying: error)
    }
  }
}
