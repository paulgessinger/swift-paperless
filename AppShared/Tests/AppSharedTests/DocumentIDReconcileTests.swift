import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite
struct DocumentIDReconcileTests {
  private actor RequestLog {
    private(set) var names: [String] = []
    func record(_ name: String) { names.append(name) }
  }

  private static let watermark = Date(timeIntervalSince1970: 1000)

  /// A document the delta leaves alone: its `modified` is below the watermark.
  private static func old(_ id: UInt) -> Document {
    var result = document(id)
    result.modified = Date(timeIntervalSince1970: 500)
    return result
  }

  /// A harness whose server and cache both hold `ids`, with the watermark
  /// above them unless `watermark` is `false`, and the attribute comparison not
  /// due. `seeded` runs the one-time seed to its end.
  private static func harness(
    ids: [UInt], seeded: Bool, watermark: Bool = true
  ) async throws -> StoreHarness {
    let harness = try await StoreHarness.make(documents: seeded ? [] : ids.map(old))
    for id in ids {
      _ = try await harness.transient.update(document: old(id))
    }
    if seeded {
      let stored = StoredConnection(
        id: harness.serverID, url: URL(string: "https://paperless.example.com/api/")!,
        extraHeaders: [], user: StoreHarness.user)
      await harness.session.sync(stored: stored, phases: [.seed])
    }
    if watermark {
      try await harness.database.setDeltaWatermark(Self.watermark, serverID: harness.serverID)
    }
    // Compared just now, so these passes list ids.
    try await harness.database.setAttributesComparedAt(Date(), serverID: harness.serverID)
    return harness
  }

  private static func cachedIDs(_ harness: StoreHarness) async throws -> Set<UInt> {
    try await harness.database.allDocumentIDs(serverID: harness.serverID)
  }

  @Test("A listed document without a row is fetched, though the delta cannot see it")
  func fetchesUnknownDocuments() async throws {
    let harness = try await Self.harness(ids: [1, 2], seeded: true)
    #expect(try await Self.cachedIDs(harness) == [1, 2])
    // As after a restore from the trash: listed again, `modified` unchanged.
    _ = try await harness.transient.update(document: Self.old(3))

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(try await Self.cachedIDs(harness) == [1, 2, 3])
  }

  @Test("Nothing is fetched while the seed is incomplete")
  func skipsFetchBeforeSeed() async throws {
    let harness = try await Self.harness(ids: [1], seeded: false)
    _ = try await harness.transient.update(document: Self.old(2))

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(try await Self.cachedIDs(harness) == [1])
  }

  @Test("An empty cache is swept once the seed has completed")
  func sweepsEmptyCacheAfterSeed() async throws {
    let harness = try await Self.harness(ids: [1], seeded: true)
    try await harness.transient.delete(document: Self.old(1))
    #expect(await harness.session.reconcileDocuments(force: true).isClean)
    #expect(try await Self.cachedIDs(harness).isEmpty)
    // Restored from the trash: listed again, `modified` unchanged.
    try await harness.transient.restoreTrash(documents: [1])

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(try await Self.cachedIDs(harness) == [1])
  }

  @Test("An empty cache is not swept while the seed is incomplete")
  func skipsEmptyCacheBeforeSeed() async throws {
    let harness = try await Self.harness(ids: [], seeded: false)
    _ = try await harness.transient.update(document: Self.old(1))
    let requests = RequestLog()
    harness.transient.onRequest = { name in await requests.record(name) }

    let backend = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)
    try await backend.reconcileDocumentIDs()

    #expect(await requests.names.isEmpty)
    #expect(try await Self.cachedIDs(harness).isEmpty)
  }

  @Test("Every listed document without a row is fetched, past one request's worth")
  func fetchesMoreThanOneChunk() async throws {
    let harness = try await Self.harness(ids: [1], seeded: true)
    for id: UInt in 2...151 {
      _ = try await harness.transient.update(document: Self.old(id))
    }
    let requests = RequestLog()
    harness.transient.onRequest = { name in await requests.record(name) }

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(try await Self.cachedIDs(harness) == Set(1...151))
    #expect(await requests.names.count { $0 == "documentsByID" } == 2)
  }

  @Test("A fetched document does not move the first delta's baseline past an older edit")
  func baselinesBeforeFetching() async throws {
    let harness = try await Self.harness(ids: [1], seeded: true, watermark: false)
    var edited = Self.old(1)
    edited.title = "edited"
    edited.modified = Date(timeIntervalSince1970: 600)
    _ = try await harness.transient.update(document: edited)
    var newer = Self.old(2)
    newer.modified = Date(timeIntervalSince1970: 700)
    _ = try await harness.transient.update(document: newer)

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(try await Self.cachedIDs(harness) == [1, 2])
    #expect(
      try await harness.database.document(serverID: harness.serverID, id: 1)?.title == "edited")
  }

  @Test("A kept document without a row is left to the kept-offline sweep")
  func leavesKeptDocumentsToKeptSweep() async throws {
    let harness = try await Self.harness(ids: [1], seeded: true)
    _ = try await harness.transient.update(document: Self.old(2))
    try await harness.database.setKeptOffline(
      serverID: harness.serverID, documentID: 2, kept: true)
    let backend = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)

    try await backend.reconcileDocumentIDs()
    #expect(try await Self.cachedIDs(harness) == [1])

    // The count is what makes the reconcile queue the document's files.
    #expect(try await backend.reconcileKeptOffline(progress: nil) == 1)
    #expect(try await Self.cachedIDs(harness) == [1, 2])
  }

  @Test("A cached document the server no longer lists is dropped", arguments: [true, false])
  func dropsDeletedDocuments(seeded: Bool) async throws {
    let harness = try await Self.harness(ids: [1, 2], seeded: seeded)
    try await harness.transient.delete(document: Self.old(2))

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(try await Self.cachedIDs(harness) == [1])
  }

  @Test("A document a page shift leaves out of the id list keeps its row and its keep-offline mark")
  func survivesPageShift() async throws {
    let harness = try await Self.harness(ids: [1, 2, 3, 4], seeded: true)
    try await harness.database.setKeptOffline(
      serverID: harness.serverID, documentID: 3, kept: true)
    // Deleting 1 after the first page [1, 2] makes offset 2 of [2, 3, 4] the
    // second page: the list is [1, 2, 4], without the live 3.
    let transient = harness.transient
    transient.documentIDPageSize = 2
    let pages = RequestLog()
    transient.onRequest = { name in
      guard name == "documentIDs" else { return }
      await pages.record(name)
      if await pages.names.count == 2 { try? await transient.delete(document: Self.old(1)) }
    }
    let backend = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)

    try await backend.reconcileDocumentIDs()

    // 1 was still listed by the first page.
    #expect(try await Self.cachedIDs(harness) == [1, 2, 3, 4])
    #expect(try await harness.database.keptOfflineIDs(serverID: harness.serverID) == [3])

    // The next pass lists [2, 3, 4].
    try await backend.reconcileDocumentIDs()

    #expect(try await Self.cachedIDs(harness) == [2, 3, 4])
    #expect(try await harness.database.keptOfflineIDs(serverID: harness.serverID) == [3])
  }

  @Test("A kept document deleted on the server is dropped once the server confirms it")
  func dropsConfirmedDeletion() async throws {
    let harness = try await Self.harness(ids: [1, 2], seeded: true)
    try await harness.database.setKeptOffline(
      serverID: harness.serverID, documentID: 2, kept: true)
    try await harness.transient.delete(document: Self.old(2))
    let requests = RequestLog()
    harness.transient.onRequest = { name in await requests.record(name) }

    let backend = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)
    try await backend.reconcileDocumentIDs()

    #expect(await requests.names.filter { $0 == "documentsByID" }.count == 1)
    #expect(try await Self.cachedIDs(harness) == [1])
    #expect(try await harness.database.keptOfflineIDs(serverID: harness.serverID).isEmpty)

    // Nothing left to confirm: the id list is the only request.
    try await backend.reconcileDocumentIDs()
    #expect(await requests.names.filter { $0 == "documentsByID" }.count == 1)
  }

  @Test("A document deleted in the app while its fetch is in flight stays deleted")
  func keepsLocalDeletionDuringFetch() async throws {
    let harness = try await Self.harness(ids: [1], seeded: true)
    _ = try await harness.transient.update(document: Self.old(2))
    let backend = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)
    // The hook runs once the answer holds document 2, before it is returned.
    harness.transient.onRequest = { name in
      guard name == "documentsByID" else { return }
      try? await backend.delete(document: Self.old(2))
    }

    try await backend.reconcileDocumentIDs()

    #expect(try await Self.cachedIDs(harness) == [1])
    #expect(try await harness.transient.document(id: 2) == nil)
  }

  @Test("A document deleted between the id list and the fetch does not fail the sweep")
  func toleratesDeletionDuringFetch() async throws {
    let harness = try await Self.harness(ids: [1], seeded: true)
    _ = try await harness.transient.update(document: Self.old(2))
    _ = try await harness.transient.update(document: Self.old(3))
    // The id list is read from a snapshot taken before its first request, so
    // deleting during that request leaves 2 listed and gone when fetched.
    let transient = harness.transient
    transient.onRequest = { name in
      guard name == "fetch" else { return }
      try? await transient.delete(document: Self.old(2))
    }

    let backend = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)
    try await backend.reconcileDocumentIDs()

    #expect(try await Self.cachedIDs(harness) == [1, 3])
  }
}
