import Common
import CommonTestSupport
import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite("Keeping no server data on the device")
final class InMemoryModeTests {
  private let directory: URL

  init() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("InMemoryModeTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(at: directory) }

  private func write(_ path: String) throws -> URL {
    let url = directory.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("content".utf8).write(to: url)
    return url
  }

  private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  /// A stack over a file database with its cache in memory, and one
  /// *Entire library* server.
  private func makeStack(serverID: UUID) throws -> AppStack {
    let database = try Database(
      path: directory.appendingPathComponent("Database/db.sqlite"), keepsCacheInMemory: true)
    try database.upsertConnection(
      ConnectionRecord(
        id: serverID, url: URL(string: "https://paperless.example.com/api/")!,
        user: .init(id: 1, isSuperUser: true, username: "preview"),
        offlineBrowsingMode: "entireLibrary"))
    return AppStack(
      database: database, contentStore: try InMemoryMode.makeContentStore(in: directory))
  }

  @Test("The app applies the choice when it launches, and the extension follows the app")
  func extensionFollowsTheApp() throws {
    let suite = "InMemoryModeTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let app = SettingsStore(suites: [.shared: defaults])
    let shareExtension = SettingsStore(suites: [.shared: defaults])

    #expect(!InMemoryMode.resolve(settings: shareExtension, isApp: false))
    app[.keepsCacheInMemory] = true
    // The running app still caches to the file.
    #expect(!InMemoryMode.resolve(settings: shareExtension, isApp: false))
    #expect(InMemoryMode.resolve(settings: app, isApp: true))
    #expect(InMemoryMode.resolve(settings: shareExtension, isApp: false))

    app[.keepsCacheInMemory] = false
    #expect(InMemoryMode.resolve(settings: shareExtension, isApp: false))
    #expect(!InMemoryMode.resolve(settings: app, isApp: true))
    #expect(!InMemoryMode.resolve(settings: shareExtension, isApp: false))
  }

  @Test("Launching removes the cached files and nothing else from the container")
  func launchRemovesLeftovers() throws {
    let container = directory.appendingPathComponent("container")
    let temporary = directory.appendingPathComponent("tmp")
    let cached = [
      try write("container/Library/Application Support/ContentStore/a"),
      try write("container/Caches/ThumbnailVariants/a"),
      try write("container/Caches/ContentStore/a"),
      try write("container/Caches/Nuke/a"),
      try write("tmp/Share-1/invoice.pdf"),
    ]
    let kept = [
      try write("container/Library/Application Support/Database/swift-paperless.sqlite"),
      try write("container/Library/Application Support/PendingImports/a"),
      // A shortcut can stage its upload before the cleanup looks.
      try write("tmp/\(InMemoryMode.shortcutUploadsDirectoryName)/invoice.pdf"),
    ]
    let store = try InMemoryMode.makeContentStore(in: temporary)

    // Back to keeping data: only what the mode itself left goes.
    InMemoryMode.remove(
      InMemoryMode.leftovers(
        keepsCacheInMemory: false, container: container, temporary: temporary))
    #expect(!exists(store.root))
    #expect(cached.allSatisfy(exists))

    InMemoryMode.remove(
      InMemoryMode.leftovers(keepsCacheInMemory: true, container: container, temporary: temporary))
    #expect(!cached.contains(where: exists))
    #expect(kept.allSatisfy(exists))
  }

  @Test("The Share Extension clears its own temporary directory only")
  func extensionRemovesLeftovers() throws {
    let cached = try write("container/Caches/ThumbnailVariants/a")
    let received = try write("tmp/Import.pdf")

    InMemoryMode.remove(
      InMemoryMode.leftovers(
        keepsCacheInMemory: true, container: nil,
        temporary: directory.appendingPathComponent("tmp")))

    #expect(!exists(received))
    #expect(exists(cached))
  }

  @Test("Leaving the app removes its files and their rows, but not the cached documents")
  func backgroundRemovesFiles() async throws {
    let serverID = UUID()
    let stack = try makeStack(serverID: serverID)
    let store = try #require(stack.contentReclaimer.store)
    try await stack.database.upsertDocuments([document(1)], serverID: serverID)
    let key = ContentStore.Key(serverID: serverID, versionID: 1, kind: .archive)
    try store.storeData(Data("PDF".utf8), for: key)
    try await stack.contentReclaimer.recordStore(
      key, documentID: 1, size: 3, modified: nil, checksum: nil, storedAt: Date(), accessed: true)
    let preview = try #require(
      NamedFileLink.stage(
        store.url(for: key), as: "photo.jpg", in: InMemoryMode.previews(in: store.root)))

    await stack.removeSessionFiles()

    #expect(!store.exists(key))
    #expect(!exists(preview))
    #expect(try await stack.database.allFileKeys().isEmpty)
    #expect(try await stack.database.documentCount(serverID: serverID) == 1)
  }

  @Test("The server's offline mode has no effect and is kept for later")
  func storedModeSurvives() throws {
    let serverID = UUID()
    let stack = try makeStack(serverID: serverID)
    let manager = stack.connectionManager
    manager.setActiveConnection(id: serverID, animated: false)

    #expect(manager.activeOfflineBrowsingMode == .recentlyBrowsed)
    let repository = CachingRepository(
      wrapping: TransientRepository(), database: stack.database, serverID: serverID)
    #expect(repository.offlineBrowsingMode == .recentlyBrowsed)
    #expect(!BackgroundSync.hasLibraryServer(in: stack))
    #expect(!BackgroundSync.isUseful(in: stack))

    manager.setOfflineBrowsingMode(.libraryText)
    // Any other change writes the whole row back.
    manager.setSyncOverCellular(true)

    #expect(
      try stack.database.connection(id: serverID)?.offlineBrowsingMode == "entireLibrary")
  }

  @Test("The library's metadata is not seeded into memory")
  func seedIsSkipped() async throws {
    let serverID = UUID()
    let key = QueryKey(serverID: serverID, filter: .default)
    let stored = try Database.inMemory()
    try stored.upsertConnection(
      ConnectionRecord(
        id: serverID, url: URL(string: "https://paperless.example.com/api/")!,
        user: .init(id: 1, isSuperUser: true, username: "preview")))
    for (database, seeds) in [
      (stored, true), (try makeStack(serverID: serverID).database, false),
    ] {
      let repository = CachingRepository(
        wrapping: TransientRepository(), database: database, serverID: serverID)
      try await repository.seedLibrary(progress: nil)
      let completed = try await database.queryFillCompletedAt(queryKey: key, serverID: serverID)
      #expect((completed != nil) == seeds)
    }
  }

  @Test("The document sweep lists only ids, not every document's attributes")
  func sweepComparesNothing() async throws {
    let serverID = UUID()
    let database = try makeStack(serverID: serverID).database
    try await database.upsertDocuments([document(1)], serverID: serverID)
    let repository = CachingRepository(
      wrapping: TransientRepository(), database: database, serverID: serverID)

    try await repository.reconcileDocumentIDs()

    // The server has no documents, so the sweep did run.
    #expect(try await database.documentCount(serverID: serverID) == 0)
    #expect(try await database.attributesComparedAt(serverID: serverID) == nil)
  }

  @Test("Documents can be kept offline only while the cache outlives the app")
  func keepingOffline() throws {
    #expect(
      DocumentStore(registry: AppStack(database: try Database.seeded()).sessionRegistry)
        .canKeepOffline)
    #expect(
      try !DocumentStore(registry: makeStack(serverID: UUID()).sessionRegistry).canKeepOffline)
  }
}
