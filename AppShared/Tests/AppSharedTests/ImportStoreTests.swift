import Foundation
import Persistence
import Testing

@testable import AppShared

/// An ``ImportStore`` over an in-memory database with two servers and a
/// temporary file store.
struct ImportHarness {
  let server = UUID()
  let other = UUID()
  let database: Database
  let store: ImportStore
  let fixtures: URL

  init(now: @escaping @Sendable () -> Date = { .now }) throws {
    database = try Database.seeded(serverID: server)
    try database.upsertConnection(
      ConnectionRecord(
        id: other, url: URL(string: "https://other.example.com/api/")!,
        user: .init(id: 1, isSuperUser: false, username: "alice")))
    fixtures = try ImportFixtures.directory()
    store = ImportStore(
      database: database, files: try ImportFixtures.store(), allowsInMemoryDatabase: true,
      now: now)
  }

  func source(_ name: String, bytes: Int = 16) throws -> ImportSource {
    ImportSource(url: try ImportFixtures.file(name, bytes: bytes, in: fixtures))
  }

  /// One single-file draft per name, on `server` unless told otherwise.
  func drafts(_ names: String..., on serverID: UUID? = nil) async throws -> [PendingImport] {
    try await store.createDrafts(
      documents: try names.map { [try source($0)] }, serverID: serverID ?? server, origin: .app)
  }

  func state(_ id: UUID) async throws -> PendingImportRecord.State? {
    try await database.pendingImport(id: id)?.record.state
  }

  func exists(_ pending: PendingImport) -> Bool {
    FileManager.default.fileExists(atPath: store.files.directory(for: pending.id).path)
  }
}

@Suite("Import store")
struct ImportStoreTests {
  @Test("Drafts are created with their files, a batch and a title from the filename")
  func createDrafts() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.store.createDrafts(
      documents: [
        [try harness.source("Invoice March.pdf")],
        [try harness.source("page1.jpg"), try harness.source("page2.jpg")],
      ],
      serverID: harness.server, origin: .shareExtension, sourceApp: "Mail",
      metadata: PendingImportMetadata(tags: [.init(id: 3, name: "Inbox")]))

    #expect(drafts.map(\.record.metadata.title) == ["Invoice March", "page1"])
    #expect(drafts.map(\.files.count) == [1, 2])
    #expect(drafts.map(\.record.batchPosition) == [0, 1])
    #expect(drafts[0].record.batchId != nil)
    #expect(drafts[0].record.batchId == drafts[1].record.batchId)

    let stored = try await harness.database.pendingImports()
    #expect(stored == drafts)
    #expect(stored.allSatisfy { $0.record.state == .draft && $0.record.sourceApp == "Mail" })
    #expect(stored.allSatisfy { $0.record.metadata.tags == [.init(id: 3, name: "Inbox")] })
    for file in stored.flatMap(\.files) {
      #expect(FileManager.default.fileExists(atPath: harness.store.files.url(for: file).path))
    }
    // Their rows are written, so nothing marks them as incoming any more.
    #expect(try await harness.store.removeOrphanedFiles().isEmpty)
  }

  @Test("A failed creation leaves neither rows nor files")
  func createDraftsFailure() async throws {
    let harness = try ImportHarness()
    let missing = ImportSource(url: harness.fixtures.appendingPathComponent("missing.pdf"))

    await #expect(throws: (any Error).self) {
      try await harness.store.createDrafts(
        documents: [[try harness.source("a.pdf")], [missing]], serverID: harness.server,
        origin: .app)
    }
    #expect(try await harness.database.pendingImports().isEmpty)
    let left = try FileManager.default.contentsOfDirectory(atPath: harness.store.files.root.path)
    #expect(left.isEmpty)
  }

  @Test("An in-memory database refuses to take imports")
  func refusesInMemory() async throws {
    let harness = try ImportHarness()
    let strict = ImportStore(database: harness.database, files: harness.store.files)

    await #expect(throws: ImportStore.StoreError.notPersistent) {
      try await strict.createDrafts(
        documents: [[try harness.source("a.pdf")]], serverID: harness.server, origin: .app)
    }
  }

  @Test("Only a draft's metadata can change")
  func metadataOnlyOnDrafts() async throws {
    let harness = try ImportHarness()
    let draft = try await harness.drafts("a.pdf")[0]

    try await harness.store.updateMetadata(id: draft.id, of: harness.server) {
      $0.title = "Renamed"
    }
    #expect(
      try await harness.database.pendingImport(id: draft.id)?.record.metadata.title == "Renamed")

    try await harness.store.enqueue([draft.id], of: harness.server)
    await #expect(throws: ImportTransitionError.notADraft(.queued)) {
      try await harness.store.updateMetadata(id: draft.id, of: harness.server) {
        $0.title = "Too late"
      }
    }
  }

  @Test("An illegal transition is refused and changes none of the imports")
  func illegalTransition() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf")
    try await harness.store.enqueue([drafts[1].id], of: harness.server)

    await #expect(throws: ImportTransitionError.notADraft(.queued)) {
      try await harness.store.enqueue(drafts.map(\.id), of: harness.server)
    }
    #expect(try await harness.state(drafts[0].id) == .draft)

    await #expect(throws: ImportTransitionError.illegal(transition: "retry", from: .draft)) {
      try await harness.store.retry(drafts[0].id)
    }
  }

  @Test("A failed import is retried, or edited as a draft and queued again")
  func retryAndEdit() async throws {
    let harness = try ImportHarness()
    let draft = try await harness.drafts("a.pdf")[0]
    let failure = ImportFailure(kind: .http, status: 500, serverReached: true)
    try await harness.store.enqueue([draft.id], of: harness.server)
    try await harness.store.apply(.beginUpload(filename: "a.pdf"), to: draft.id)
    try await harness.store.apply(.fail(failure), to: draft.id)

    try await harness.store.retry(draft.id)
    #expect(try await harness.state(draft.id) == .queued)

    try await harness.store.apply(.beginUpload(filename: "a.pdf"), to: draft.id)
    try await harness.store.apply(.fail(failure), to: draft.id)

    try await harness.store.edit(draft.id)
    #expect(try await harness.state(draft.id) == .draft)
    try await harness.store.updateMetadata(id: draft.id, of: harness.server) { $0.title = "Fixed" }
    try await harness.store.enqueue([draft.id], of: harness.server)
    #expect(try await harness.database.pendingImport(id: draft.id)?.record.attemptCount == 2)
  }

  @Test("Discarding deletes rows and files in the given states")
  func discard() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf", "c.pdf")
    try await harness.store.enqueue([drafts[1].id], of: harness.server)

    let ids = [drafts[0].id, drafts[1].id, UUID()]
    #expect(try await harness.store.discard(ids, in: [.failed]).isEmpty)
    let discarded = try await harness.store.discard(ids, in: [.draft, .queued])

    #expect(Set(discarded) == Set(ids.prefix(2)))
    #expect(try await harness.database.pendingImports().map(\.id) == [drafts[2].id])
    #expect(!harness.exists(drafts[0]))
    #expect(!harness.exists(drafts[1]))
    #expect(harness.exists(drafts[2]))
  }

  @Test("Removing a server deletes its pending imports and their files")
  func serverRemoval() async throws {
    let harness = try ImportHarness()
    let mine = try await harness.drafts("a.pdf", "b.pdf")
    let theirs = try await harness.drafts("c.pdf", on: harness.other)

    try harness.database.deleteConnection(id: harness.server)
    let removed = try await harness.store.removeOrphanedFiles()

    #expect(Set(removed) == Set(mine.map(\.id)))
    #expect(try await harness.database.pendingImports().map(\.id) == theirs.map(\.id))
    #expect(mine.allSatisfy { !harness.exists($0) })
    #expect(harness.exists(theirs[0]))
  }
}
