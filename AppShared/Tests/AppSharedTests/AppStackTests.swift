import Common
import CommonTestSupport
import DataModel
import Foundation
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite
struct AppStackTests {
  @Test("The connection manager reads the servers from the stack's database")
  func connectionManagerSharesDatabase() throws {
    let serverID = UUID()
    let stack = AppStack(database: try Database.seeded(serverID: serverID))

    #expect(stack.connectionManager.connections.keys.contains(serverID))
  }

  @Test("The registry hands out one session per server")
  func oneSessionPerServer() throws {
    let serverID = UUID()
    let stack = AppStack(database: try Database.seeded(serverID: serverID))

    let first = stack.sessionRegistry.session(for: serverID)
    #expect(stack.sessionRegistry.session(for: serverID) === first)
    #expect(stack.sessionRegistry.session(for: UUID()) !== first)
  }

  @Test("The registry reports a removed server, for the files that live outside the database")
  func serverRemovalIsReported() async throws {
    let serverID = UUID()
    let stack = AppStack(database: try Database.seeded(serverID: serverID))
    var removed: Set<UUID> = []
    stack.sessionRegistry.onServersRemoved = { removed = $0 }
    stack.sessionRegistry.start()

    _ = try stack.database.deleteConnection(id: serverID)

    try await waitUntil({ removed == [serverID] }, "the removal was never reported")
  }

  @Test("Removing a server removes the files of its pending imports")
  func serverRemovalRemovesImportFiles() async throws {
    let serverID = UUID()
    let files = try ImportFixtures.store()
    let stack = AppStack(database: try Database.seeded(serverID: serverID), importFiles: files)
    #expect(stack.importUploadSession == nil, "only the app process may own the session")
    let store = ImportStore(
      database: stack.database, files: files, allowsInMemoryDatabase: true)
    let source = ImportSource(
      url: try ImportFixtures.file("a.pdf", in: try ImportFixtures.directory()))
    let draft = try await store.createDrafts(
      documents: [[source]], serverID: serverID, origin: .app)[0]
    stack.sessionRegistry.start()

    _ = try stack.database.deleteConnection(id: serverID)

    try await waitUntil(
      { !FileManager.default.fileExists(atPath: files.directory(for: draft.id).path) },
      "the import's files were never removed")
    #expect(try await stack.database.pendingImports().isEmpty)
  }

  @Test("A stack without a place for import files takes no imports")
  func importsNeedFiles() throws {
    let stack = AppStack(database: try Database.seeded())
    #expect(stack.importStore == nil)
    #expect(stack.importEngine == nil)
    #expect(stack.importReconciler == nil)
  }

  @Test("A discarded stack leaves nothing of its import queue behind")
  func discardedStackFreesImportQueue() async throws {
    let suspension = DatabaseSuspensionController()
    var stack: AppStack? = AppStack(
      database: try Database.seeded(serverID: UUID()), suspension: suspension,
      importFiles: try ImportFixtures.store())
    weak let engine = stack?.importEngine
    weak let reconciler = stack?.importReconciler
    #expect(engine != nil)
    #expect(reconciler != nil)

    stack = nil

    try await waitUntil(
      { engine == nil && reconciler == nil }, "the suspension still holds the import queue")
  }

  @Test("Only a stack asked to builds the file downloader, and hands it to the registry")
  func fileDownloaderIsOptIn() async throws {
    let serverID = UUID()
    let plain = AppStack(database: try Database.seeded(serverID: serverID))
    #expect(plain.fileDownloader == nil)

    let store = try makeStore()
    let stack = AppStack(
      database: try Database.seeded(serverID: serverID), contentStore: store,
      ownsBackgroundSessions: true, fileDownloaderSession: StubDownloadURLProtocol.makeSession)
    let downloader = try #require(stack.fileDownloader)
    #expect(stack.sessionRegistry.fileDownloader === downloader)
    #expect(
      AppStack(database: try Database.seeded(), ownsBackgroundSessions: true).fileDownloader == nil)
    await downloader.invalidate()
  }

  @Test("With the cache in memory, the app still uploads in the background but downloads nothing")
  func inMemoryCacheKeepsUploads() async throws {
    let database = try Database(
      path: try ImportFixtures.directory().appendingPathComponent("db.sqlite"),
      keepsCacheInMemory: true)
    let serverID = UUID()
    try database.upsertConnection(
      ConnectionRecord(
        id: serverID, url: URL(string: "https://paperless.example.com/api/")!,
        user: .init(id: 1, isSuperUser: true, username: "preview")))
    let stack = AppStack(
      database: database, contentStore: try makeStore(), importFiles: try ImportFixtures.store(),
      ownsBackgroundSessions: true,
      importUploadSession: {
        URLSession(configuration: .ephemeral, delegate: $0, delegateQueue: nil)
      })
    #expect(stack.fileDownloader == nil)
    #expect(stack.importUploadSession != nil)

    let source = ImportSource(
      url: try ImportFixtures.file("a.pdf", in: try ImportFixtures.directory()))
    let draft = try #require(
      try await stack.importStore?.createDrafts(
        documents: [[source]], serverID: serverID, origin: .app
      ).first)
    let onDisk = try Database(path: try #require(database.fileURL))
    #expect(try await onDisk.pendingImport(id: draft.id) != nil)

    // What is not sent outlives a launch, a finished upload does not.
    let imports = try #require(stack.importStore)
    #expect(try await imports.pruneHistory().isEmpty)
    try await imports.enqueue([draft.id], of: serverID)
    try await imports.apply(.beginUpload(filename: "a.pdf"), to: draft.id)
    try await imports.apply(.accept(taskUUID: nil), to: draft.id)
    try await imports.apply(.consume(documentID: 1, duplicateOf: nil), to: draft.id)
    #expect(try await imports.pruneHistory() == [draft.id])
  }

  @Test("Leaving Entire library calls the server's downloads off and removes the unopened archives")
  func downgradeRemovesUnopenedArchives() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let serverID = UUID()
    var document = document(1)
    document.modified = Date(timeIntervalSince1970: 500)
    let database = try Database.seeded(serverID: serverID, documents: [document])
    try database.upsertConnection(
      ConnectionRecord(
        id: serverID, url: URL(string: "https://paperless.example.com/api/")!,
        user: .init(id: 1, isSuperUser: true, username: "preview"),
        offlineBrowsingMode: "entireLibrary"))
    let store = try makeStore()
    let stack = AppStack(
      database: database, contentStore: store, ownsBackgroundSessions: true,
      fileDownloaderSession: StubDownloadURLProtocol.makeSession)
    let downloader = try #require(stack.fileDownloader)
    let key = ContentStore.Key(serverID: serverID, versionID: 1, kind: .archive)
    try store.storeData(Data("PDF".utf8), for: key)
    try await stack.contentReclaimer.recordStore(
      key, documentID: 1, size: 3, modified: document.modified, checksum: nil, storedAt: Date(),
      accessed: false)
    try await database.setLibraryCoverageAt(Date(), serverID: serverID)
    stack.connectionManager.setActiveConnection(id: serverID, animated: false)

    stack.connectionManager.setOfflineBrowsingMode(.recentlyBrowsed)

    // The reset ran, and nothing is left to download for the server.
    try await waitUntil { try await database.libraryCoverageAt(serverID: serverID) == nil }
    #expect(try await downloader.refill(serverID: serverID) == .complete)
    // Under the budget, but nobody opened it.
    try await waitUntil { !store.exists(key) }
    #expect(try await database.allFileKeys().isEmpty)
    await downloader.invalidate()
  }

  @Test("Opening a document counts its stored files as accessed, its version's only")
  func openingRecordsAccess() async throws {
    let serverID = UUID()
    let database = try Database.seeded(serverID: serverID, documents: [document(1), document(2)])
    let stack = AppStack(database: database, contentStore: try makeStore())
    for id: UInt in [1, 2] {
      for kind in [ContentStore.Kind.archive, .content, .thumbnail] {
        try await stack.contentReclaimer.recordStore(
          ContentStore.Key(serverID: serverID, versionID: id, kind: kind), documentID: id, size: 1,
          modified: nil, checksum: nil, storedAt: Date(), accessed: false)
      }
    }
    let store = DocumentStore(registry: stack.sessionRegistry)
    let stored = try #require(stack.connectionManager.connections[serverID])
    try await store.activate(connection: stored, reload: false)

    await store.recordOpened(document(1))

    let opened = try await database.allFiles().filter { $0.lastAccessedAt != nil }
    #expect(opened.map(\.documentId) == [1, 1, 1])
  }

  @Test(
    "Every mode switch runs the downgrade work exactly when it stops keeping something",
    arguments: OfflineBrowsingMode.allCases, OfflineBrowsingMode.allCases)
  func modeSwitches(from: OfflineBrowsingMode, to: OfflineBrowsingMode) async throws {
    let serverID = UUID()
    let database = try Database.seeded(serverID: serverID)
    try database.upsertConnection(
      ConnectionRecord(
        id: serverID, url: URL(string: "https://paperless.example.com/api/")!,
        user: .init(id: 1, isSuperUser: true, username: "preview"),
        offlineBrowsingMode: from.rawValue))
    try await database.setLibraryCoverageAt(Date(), serverID: serverID)
    let manager = AppStack(database: database).connectionManager
    manager.setActiveConnection(id: serverID, animated: false)
    let (downgrades, continuation) = AsyncStream.makeStream(of: OfflineBrowsingMode.self)
    manager.onDowngrade = { _, previous in continuation.yield(previous) }

    manager.setOfflineBrowsingMode(to)

    let isDowngrade =
      switch (from, to) {
      case (.entireLibrary, .libraryText), (.entireLibrary, .recentlyBrowsed),
        (.libraryText, .recentlyBrowsed):
        true
      default: false
      }
    if isDowngrade {
      var iterator = downgrades.makeAsyncIterator()
      #expect(await iterator.next() == from)
    } else {
      try await Task.sleep(for: .milliseconds(50))
      continuation.finish()
      for await _ in downgrades { Issue.record("not a downgrade") }
    }
    // Only Entire library has a fill state to reset.
    let coverage = try await database.libraryCoverageAt(serverID: serverID)
    #expect((coverage == nil) == (from == .entireLibrary && to != .entireLibrary))
    #expect(try database.connection(id: serverID)?.offlineBrowsingMode == to.rawValue)
  }

  @Test("The long background task is wanted by every mode that keeps something library-wide")
  func libraryServers() throws {
    for (mode, wanted) in [
      (OfflineBrowsingMode.recentlyBrowsed, false), (.libraryText, true), (.entireLibrary, true),
    ] {
      let database = try Database.seeded()
      try database.upsertConnection(
        ConnectionRecord(
          id: UUID(), url: URL(string: "https://paperless.example.com/api/")!,
          user: .init(id: 1, isSuperUser: true, username: "preview"),
          offlineBrowsingMode: mode.rawValue))
      #expect(BackgroundSync.hasLibraryServer(in: AppStack(database: database)) == wanted)
    }
  }

  private func makeStore() throws -> ContentStore {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("AppStackTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return try ContentStore(root: root)
  }

  @Test("Without a content store the stack caches no files and the reclaim is harmless")
  func noStoreNoFiles() async throws {
    let stack = AppStack(database: try Database.seeded())

    #expect(stack.sessionRegistry.contentReclaimer?.store == nil)
    let report = await stack.contentReclaimer.run(reason: .manual)
    #expect(report.removedFiles == 0)
    #expect(!report.walked)
  }
}
