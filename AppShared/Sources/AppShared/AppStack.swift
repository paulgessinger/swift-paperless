//
//  AppStack.swift
//  AppShared
//
//  The process's one database and the long-lived objects built on it.
//

import Common
import Foundation
import Persistence
import os

/// The per-process stack: the GRDB connection, the sole ``ConnectionManager``,
/// the sole ``ServerSessionRegistry``, and the sync engine and network monitor
/// on top of them.
///
/// A second set in one process would not see the first one's writes (separate
/// SQLite connections) and would sync the same server twice, so entry points
/// get it from ``AppStackHolder`` instead of building their own.
@MainActor
public final class AppStack {
  public let database: Database
  public let connectionManager: ConnectionManager
  public let sessionRegistry: ServerSessionRegistry
  /// Background work runs inside it, so the database writer is open meanwhile.
  public let suspension: DatabaseSuspensionController
  /// The cached files' index and budget, one for every server's store.
  public let contentReclaimer: ContentReclaimer
  /// Indexes the texts stored before they were indexed as they arrive.
  let textIndexer: TextIndexer
  /// The library's file downloads on the background session. Only the app
  /// process builds one: the session's identifier is the app's, and the Share
  /// Extension must not create a second session under it.
  public let fileDownloader: LibraryFileDownloader?

  /// The pending imports. `nil` without a place for their files: the
  /// in-memory fallback, which must not take imports it would lose.
  public let importStore: ImportStore?
  /// The uploads on the background session. Only in the app process, like
  /// ``fileDownloader``.
  public let importUploadSession: ImportUploadSession?
  /// Uploads the queued imports of every server. Idle until its `kick()`.
  public let importEngine: ImportUploadEngine?
  /// Follows the server tasks of accepted imports. Starts when the engine
  /// reports an accepted upload, or on its `follow()`.
  public let importReconciler: ImportTaskReconciler?
  private let importEventSubscription: Subscription?
  /// The three above as the UI drives them. Nothing uploads before its
  /// `resume()` or `save(_:)`.
  public let importQueue: ImportQueue?

  /// What the Uploads screen, its badge and the remove-server confirmation
  /// show of the pending imports. Observes nothing until its `start()`.
  public private(set) lazy var importActivity = importStore.map {
    ImportActivityModel(store: $0, engine: importEngine)
  }

  /// Lazy, so the Share Extension, which never schedules syncs, does not
  /// start a path monitor.
  public private(set) lazy var networkMonitor = NetworkMonitor()

  public private(set) lazy var syncEngine = SyncEngine(
    registry: sessionRegistry,
    manager: connectionManager,
    // Read live, per sweep, so the engine gates on the link as it is when the
    // work starts.
    linkCost: { [weak self] in self?.networkMonitor.cost ?? .unknown })

  /// - Parameters:
  ///   - contentStore: where downloaded files live; `nil` caches no files.
  ///     Only the on-disk database may be paired with the app-group store: an
  ///     index that does not outlive the process would judge every file on
  ///     disk unaccounted for.
  ///   - ownsBackgroundSessions: whether this process owns the background
  ///     sessions: the downloader's, which needs a store and a cache on disk, and
  ///     the uploads', which needs `importFiles`.
  ///   - fileDownloaderSession: a test's session in place of the background one.
  ///   - importUploadSession: the same for the uploads' session.
  ///   - importFiles: where pending imports keep their files; `nil` takes no
  ///     imports.
  init(
    database: Database, suspension: DatabaseSuspensionController? = nil,
    contentStore: ContentStore? = nil, importFiles: ImportFileStore? = nil,
    ownsBackgroundSessions: Bool = false,
    fileDownloaderSession: ((URLSessionDownloadDelegate) -> URLSession)? = nil,
    importUploadSession: ((URLSessionDataDelegate) -> URLSession)? = nil
  ) {
    self.database = database
    let suspension = suspension ?? DatabaseSuspensionController()
    self.suspension = suspension
    let connectionManager = ConnectionManager(database: database)
    self.connectionManager = connectionManager
    let contentReclaimer =
      database.keepsCacheInMemory
      ? ContentReclaimer(
        database: database, store: contentStore, budget: StoragePolicy.inMemoryDocumentBudgetBytes,
        thumbnailBudget: StoragePolicy.inMemoryThumbnailBudgetBytes)
      : ContentReclaimer(database: database, store: contentStore)
    self.contentReclaimer = contentReclaimer
    textIndexer = TextIndexer(database: database, store: contentStore)
    // The downloader needs the registry, for a server's repository, and the
    // registry is built with the downloader, to hand it to every session. So
    // the downloader's lookup reads the registry from a box filled once the
    // registry exists.
    let registryBox = RegistryBox()
    let fileDownloader: LibraryFileDownloader? =
      if ownsBackgroundSessions, !database.keepsCacheInMemory, let contentStore {
        LibraryFileDownloader(
          database: database, store: contentStore, index: contentReclaimer,
          suspension: suspension,
          servers: { [connectionManager, registryBox] id in
            guard let stored = connectionManager.connections[id],
              let registry = registryBox.registry
            else { return nil }
            return LibraryDownloadServer(
              syncOverCellular: stored.syncOverCellular,
              scope: stored.offlineBrowsingMode.keepsLibraryFiles ? .library : .keptOffline,
              repository: { try await registry.session(for: id).prepareRepository(for: stored) })
          },
          allServerIDs: { [connectionManager] in Array(connectionManager.connections.keys) },
          identityName: { [database] id in (try? database.connection(id: id))?.identity },
          makeSession: fileDownloaderSession ?? LibraryFileDownloader.makeBackgroundSession)
      } else {
        nil
      }
    self.fileDownloader = fileDownloader
    let sessionRegistry = ServerSessionRegistry(
      database: database, manager: connectionManager, suspension: suspension,
      contentReclaimer: contentReclaimer, fileDownloader: fileDownloader)
    self.sessionRegistry = sessionRegistry
    registryBox.registry = sessionRegistry
    let importStore = importFiles.map { ImportStore(database: database, files: $0) }
    self.importStore = importStore
    // The server's own repository stack, so an upload passes the same
    // needs-auth interception as every other call.
    let importTransport: @Sendable (UUID) async throws -> any ImportTransport = {
      @MainActor [connectionManager, weak sessionRegistry] id in
      guard let stored = connectionManager.connections[id], let sessionRegistry else {
        throw ImportTransportError.unknownServer(id)
      }
      return RepositoryImportTransport(
        repository: try await sessionRegistry.session(for: id).prepareRepository(for: stored))
    }
    let importWork: ImportUploadEngine.WorkRunner = { work in
      await suspension.performBackgroundWork { await work() }
    }
    let importUploadSession: ImportUploadSession? =
      if ownsBackgroundSessions, importStore != nil {
        ImportUploadSession(
          identityName: { [database] id in (try? database.connection(id: id))?.identity },
          makeSession: importUploadSession ?? ImportUploadSession.makeBackgroundSession)
      } else {
        nil
      }
    self.importUploadSession = importUploadSession
    let importEngine = importStore.map {
      ImportUploadEngine(
        store: $0, transport: importTransport, transfers: importUploadSession,
        ownsQueue: ownsBackgroundSessions, performWork: importWork)
    }
    self.importEngine = importEngine
    let importReconciler = importStore.map {
      ImportTaskReconciler(store: $0, transport: importTransport, performWork: importWork)
    }
    self.importReconciler = importReconciler
    importQueue =
      if let importStore, let importEngine, let importReconciler {
        ImportQueue(store: importStore, engine: importEngine, reconciler: importReconciler)
      } else {
        nil
      }
    importEventSubscription = importEngine?.events.sink { event in
      guard case .changed(_, .accepted) = event else { return }
      Task { await importReconciler?.follow() }
    }
    // Out of background time: stop the work, and let iOS have the app back
    // even if a background launch's events are not all filed.
    // Weak, since the import objects hold the suspension.
    suspension.onExpire = {
      [weak sessionRegistry, weak fileDownloader, weak importEngine, weak importReconciler] in
      sessionRegistry?.cancelAllWork()
      fileDownloader?.finishBackgroundEvents()
      Task {
        await importEngine?.cancelAll()
        await importReconciler?.stop()
      }
    }
    // The rows went with the server; its files are only found by the walk,
    // and its downloads are called off.
    sessionRegistry.onServersRemoved = { removed in
      // Its pending imports cascaded away with the row; their uploads and
      // files did not.
      Task {
        await importEngine?.kick()
        await Self.removeOrphanedImportFiles(importStore)
      }
      Task { @MainActor in
        for serverID in removed {
          await fileDownloader?.cancel(serverID: serverID)
        }
        _ = await suspension.performBackgroundWork {
          await contentReclaimer.run(reason: .connectionRemoved)
        }
      }
    }
    // What the new mode no longer keeps goes, after the library's downloads
    // stop, unless the user opened it.
    connectionManager.onDowngrade = {
      [weak connectionManager, weak sessionRegistry] serverID, previousMode in
      // A text fill in flight would store again what goes below.
      if connectionManager?.connections[serverID]?.offlineBrowsingMode.keepsLibraryContents != true
      {
        sessionRegistry?.sessions[serverID]?.cancelLibraryContentFill()
      }
      // Without library files only kept documents download, and go on doing so.
      if previousMode.keepsLibraryFiles {
        await fileDownloader?.cancel(serverID: serverID)
      }
      await suspension.performBackgroundWork {
        do {
          try await contentReclaimer.removeUnopenedFiles(serverID: serverID)
        } catch {
          Logger.shared.error("Removing the files after a downgrade failed: \(error)")
        }
      }
    }

    // Steps the previous process never finished. Only rows older than this
    // process, so a step this one starts first is left alone.
    let launchedAt = Date()
    Task { @MainActor in
      await suspension.performBackgroundWork {
        do {
          let closed = try await database.closeInterruptedSyncSteps(before: launchedAt)
          if closed > 0 {
            Logger.sync.info("Closed \(closed, privacy: .public) interrupted sync step(s)")
          }
        } catch {
          Logger.sync.debug("Closing interrupted sync steps failed: \(error)")
        }
      }
    }
  }

  /// Remove the files this process keeps while the cache is in memory. The app
  /// calls it when it goes to the background, where it may be killed without
  /// notice. A file that is still open or staged for sharing stays readable.
  func removeSessionFiles() async {
    guard database.keepsCacheInMemory, let root = contentReclaimer.store?.root else { return }
    do {
      try await contentReclaimer.removeAllFiles(serverID: nil)
    } catch {
      Logger.shared.error("Removing the files of the in-memory cache failed: \(error)")
    }
    // After the files: a preview can no longer link to one.
    InMemoryMode.remove([InMemoryMode.previews(in: root)])
  }

  /// The once-per-launch content sweep and keychain upkeep. The app calls it;
  /// the Share Extension, which builds a stack of its own, does not walk the
  /// store on every share.
  public func runLaunchMaintenance() {
    Keychain.migrateAccessibilityIfNeeded()
    Task { @MainActor in
      // Thumbnails moved into the content store; the old cache is dead weight.
      if let root = contentReclaimer.store?.root {
        await Task.detached(priority: .utility) { LegacyThumbnailCache.remove(under: root) }.value
      }
      _ = await suspension.performBackgroundWork {
        await contentReclaimer.run(reason: .launch)
      }
      _ = await suspension.performBackgroundWork {
        await textIndexer.run()
      }
      await Self.removeOrphanedImportFiles(importStore)
      do {
        try await importStore?.pruneHistory()
      } catch {
        Logger.shared.error("Pruning the import history failed: \(error)")
      }
    }
  }

  private static func removeOrphanedImportFiles(_ store: ImportStore?) async {
    do {
      try await store?.removeOrphanedFiles()
    } catch {
      Logger.shared.error("Removing orphaned import files failed: \(error)")
    }
  }
}

/// The registry, for a closure made before it exists. Weak: the stack owns
/// the registry, and a lookup without one finds no server.
@MainActor
private final class RegistryBox {
  weak var registry: ServerSessionRegistry?
}

/// Builds the process's ``AppStack`` on first use and hands the same one to
/// every later caller: the scene, the Share Extension and the App Intents,
/// which run in the app's process.
@MainActor
public enum AppStackHolder {
  /// Whether this is the app's process rather than an extension's. The app's
  /// `AppDelegate` sets it before anything asks for the stack. Only the app owns
  /// the background sessions, for the library's downloads and for uploads, and
  /// only the app applies a change of ``InMemoryMode``.
  public static var isApp = false

  /// Whether the developer chose to open a database with a mismatched schema as
  /// it is, see ``Persistence/DatabaseError/schemaMismatch(unknownMigrations:)``.
  /// Lasts until the app is relaunched.
  public static var acceptsSchemaMismatch = false

  /// Only holds a stack over the on-disk database; the in-memory fallback is not
  /// cached so a transient failure does not outlive its cause.
  private static var cached: AppStack?

  /// The process's suspension controller. It outlives a failed or reset stack.
  /// The app attaches it to its lifecycle at launch, the Share Extension
  /// through ``ExtensionDatabaseLifecycle``.
  public static let suspension = DatabaseSuspensionController()

  /// The process's stack, opening the app-group database on first call. Throws
  /// what ``Persistence/Database`` throws.
  ///
  /// An extension's process can outlive a relaunch of the app. If the app came
  /// back in the other ``InMemoryMode``, the extension gets a new stack.
  public static func shared() throws -> AppStack {
    if isApp, let cached { return cached }
    let keepsCacheInMemory = InMemoryMode.resolve(settings: .shared, isApp: isApp)
    if let cached, cached.database.keepsCacheInMemory == keepsCacheInMemory { return cached }

    // The temporary directory is each process's own; the container is the app's
    // to clean.
    let leftovers = InMemoryMode.leftovers(
      keepsCacheInMemory: keepsCacheInMemory, container: isApp ? AppGroup.container() : nil)
    // Only the app can ask what to do about the schema.
    let opensMismatchedSchema = acceptsSchemaMismatch || !isApp
    let stack: AppStack
    if keepsCacheInMemory {
      let database = try Database(
        keepsCacheInMemory: true, opensMismatchedSchema: opensMismatchedSchema)
      InMemoryMode.keepResponsesInMemory()
      if isApp {
        LibraryFileDownloader.cancelOutstandingDownloads()
        // Nothing is kept offline any more, so don't open on that list.
        FilterModel.forgetLocalView()
      }
      stack = AppStack(
        database: database, suspension: suspension,
        contentStore: isApp ? try? InMemoryMode.makeContentStore() : nil,
        importFiles: try? ImportFileStore(), ownsBackgroundSessions: isApp)
    } else {
      stack = AppStack(
        database: try Database(opensMismatchedSchema: opensMismatchedSchema),
        suspension: suspension, contentStore: try? ContentStore(),
        importFiles: try? ImportFileStore(), ownsBackgroundSessions: isApp)
    }
    cached = stack
    if !leftovers.isEmpty {
      Task.detached(priority: .utility) { InMemoryMode.remove(leftovers) }
    }
    return stack
  }

  /// The app is going to the background. Call it before
  /// ``Persistence/DatabaseSuspensionController/didEnterBackground()``, so the
  /// removal counts as work iOS grants time for. A download that finishes
  /// later fails, until ``reopenSessionFiles()``.
  public static func removeSessionFiles() {
    guard let cached, cached.database.keepsCacheInMemory else { return }
    cached.contentReclaimer.store?.close()
    suspension.beginBackgroundWork()
    Task {
      await cached.removeSessionFiles()
      suspension.endBackgroundWork()
    }
  }

  /// The app is coming back to the foreground.
  public static func reopenSessionFiles() {
    cached?.contentReclaimer.store?.reopen()
  }

  /// The process's stack, falling back to an in-memory database instead of
  /// throwing, for entry points with no UI for a bootstrap failure.
  public static func sharedWithInMemoryFallback(context: String) -> AppStack {
    do {
      return try shared()
    } catch {
      Logger.shared.fault(
        "\(context, privacy: .public) database bootstrap failed (\(error)); falling back to in-memory"
      )
      do {
        return AppStack(database: try Database.inMemory())
      } catch {
        // `preconditionFailure` only puts its message in the crash report.
        Logger.shared.fault(
          "\(context, privacy: .public) in-memory database fallback also failed: \(error)")
        preconditionFailure("In-memory database fallback also failed: \(error)")
      }
    }
  }

  /// Drop the cached stack so the next ``shared()`` rebuilds it, after a failure
  /// or `Database.wipe()`.
  public static func reset() {
    cached = nil
  }
}
