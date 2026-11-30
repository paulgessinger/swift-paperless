import Common
import DataModel
import Foundation
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite
struct ContentFillTests {
  /// What the fill asked for, batch by batch.
  private actor Requests {
    private(set) var batches: [[UInt]] = []
    func append(_ ids: [UInt]) { batches.append(ids) }
  }

  private struct Unavailable: Error {}

  private static let modified = Date(timeIntervalSince1970: 500)

  private func harness(
    documents count: UInt, mode: String, contentStore: ContentStore? = nil
  ) async throws -> StoreHarness {
    let documents = (1...count).map { id in
      var document = document(id)
      document.modified = Self.modified
      return document
    }
    let harness = try await StoreHarness.make(documents: documents, contentStore: contentStore)
    try Self.setMode(mode, in: harness.database, serverID: harness.serverID)
    return harness
  }

  private nonisolated static func setMode(
    _ mode: String, in database: Database, serverID: UUID
  ) throws {
    try database.upsertConnection(
      ConnectionRecord(
        id: serverID,
        url: URL(string: "https://paperless.example.com/api/")!,
        user: .init(id: 1, isSuperUser: true, username: "preview"),
        offlineBrowsingMode: mode))
  }

  private func contentStore() throws -> ContentStore {
    try ContentStore(
      root: FileManager.default.temporaryDirectory
        .appendingPathComponent("ContentFillTests-\(UUID().uuidString)"))
  }

  /// The first batch the fill asked for, which a keep starts in the background;
  /// `nil` when none arrives within five seconds.
  private func firstBatch(of requests: Requests) async throws -> [UInt]? {
    for _ in 0..<2500 {
      if let batch = await requests.batches.first { return batch }
      try await Task.sleep(for: .milliseconds(2))
    }
    return nil
  }

  /// Record a fresh text row for each id, as the repository would.
  private static func record(_ ids: [UInt], in database: Database, serverID: UUID) async throws {
    for id in ids {
      try await database.recordFile(
        ContentStore.Key(serverID: serverID, versionID: id, kind: .content), documentID: id,
        size: 1, modified: modified, checksum: nil, storedAt: Date(), lastAccessedAt: Date())
    }
  }

  @Test("The fill asks for every missing text once, newest first, in batches")
  func fillsInBatches() async throws {
    let harness = try await harness(documents: 60, mode: "entireLibrary")
    let requests = Requests()
    let database = harness.database
    let serverID = harness.serverID
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      // 60 comes back without a text, and stays missing.
      let sent = ids.filter { $0 != 60 }
      try await Self.record(sent, in: database, serverID: serverID)
      return Set(sent)
    }

    let outcome = try await #require(harness.session.backend).fillContents(scope: .library)

    #expect(outcome.failed == 0)
    let batches = await requests.batches
    #expect(batches.map(\.count) == [25, 25, 10])
    #expect(batches.flatMap { $0 } == Array((1...60).reversed()))
    let left = try await database.documentsNeedingContent(
      serverID: serverID, scope: .library, limit: 100)
    #expect(left.map(\.documentID) == [60])
  }

  @Test("A failed batch is counted and the pass goes on")
  func failedBatchContinues() async throws {
    let harness = try await harness(documents: 30, mode: "entireLibrary")
    let requests = Requests()
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      if ids.first == 30 { throw Unavailable() }
      return Set(ids)
    }

    let outcome = try await #require(harness.session.backend).fillContents(scope: .library)

    #expect(outcome.failed == 25)
    #expect(outcome.failure != nil)
    #expect(await requests.batches.map(\.count) == [25, 5])
  }

  @Test("The pass stops before a batch once free space is below the floor")
  func stopsForSpace() async throws {
    let harness = try await harness(documents: 60, mode: "entireLibrary")
    let requests = Requests()
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      return Set(ids)
    }
    var checks = 0

    let outcome = try await #require(harness.session.backend).fillContents(
      scope: .library, progress: nil,
      hasRoom: {
        checks += 1
        return checks <= 1
      })

    #expect(outcome.lowStorage)
    #expect(outcome.failed == 0)
    #expect(await requests.batches.map(\.count) == [25])
  }

  @Test("The kept scope fetches only the kept documents' texts, whatever the mode")
  func keptScope() async throws {
    let harness = try await harness(documents: 5, mode: "entireLibrary")
    try await harness.database.setKeptOffline(
      serverID: harness.serverID, documentID: 2, kept: true)
    let requests = Requests()
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      return Set(ids)
    }

    _ = try await #require(harness.session.backend).fillContents(scope: .keptOffline)

    #expect(await requests.batches == [[2]])
  }

  @Test("A foreground contents phase fetches the kept documents' texts")
  func foregroundFillReachesTheTexts() async throws {
    let harness = try await harness(
      documents: 5, mode: "recentlyBrowsed", contentStore: contentStore())
    try await harness.database.setKeptOffline(
      serverID: harness.serverID, documentID: 2, kept: true)
    let requests = Requests()
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      return Set(ids)
    }

    await harness.store.fillIfEnabled(phases: [.keptContents])

    #expect(await requests.batches == [[2]])
  }

  @Test("Keeping a document fetches its text")
  func keepingFetchesTheText() async throws {
    let harness = try await harness(
      documents: 5, mode: "recentlyBrowsed", contentStore: contentStore())
    let requests = Requests()
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      return Set(ids)
    }

    try await harness.store.setKeptOffline(2, true)

    #expect(try await firstBatch(of: requests) == [2])
  }

  @Test("Keeping on an Entire library server fetches only the kept texts")
  func keepingStaysInKeptScope() async throws {
    let harness = try await harness(
      documents: 30, mode: "entireLibrary", contentStore: contentStore())
    let requests = Requests()
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      return Set(ids)
    }

    try await harness.store.setKeptOffline(2, true)

    #expect(try await firstBatch(of: requests) == [2])
    try await waitUntil({ !harness.session.isSyncing }, "the text fill never finished")
    #expect(await requests.batches == [[2]])
  }

  @Test("A library fill does not join a kept-documents fill in flight")
  func libraryFillDoesNotJoinKeptFill() async throws {
    let harness = try await harness(
      documents: 5, mode: "recentlyBrowsed", contentStore: contentStore())
    try await harness.database.setKeptOffline(
      serverID: harness.serverID, documentID: 2, kept: true)
    let requests = Requests()
    let (gate, release) = AsyncStream.makeStream(of: Void.self)
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      if ids == [2] { for await _ in gate {} }
      return Set(ids)
    }

    async let kept = harness.session.fillContents(scope: .keptOffline)
    #expect(try await firstBatch(of: requests) == [2])
    #expect(await harness.session.fillContents(scope: .library))

    #expect(await requests.batches == [[2], [5, 4, 3, 2, 1]])
    release.finish()
    #expect(await kept)
  }

  @Test(
    "A library text pass seeds the rows, then fetches every text and the details, and only kept files"
  )
  func libraryTextPass() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let harness = try await StoreHarness.make(
      fileDownloader: StoreHarness.stubbedDownloader, contentStore: contentStore())
    try Self.setMode("libraryText", in: harness.database, serverID: harness.serverID)
    for id in UInt(1)...5 {
      var document = document(id)
      document.modified = Self.modified
      _ = try await harness.transient.update(document: document)
    }
    try await harness.database.setKeptOffline(
      serverID: harness.serverID, documentID: 2, kept: true)
    let requests = Requests()
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      return Set(ids)
    }
    let phases = SyncPlan.phases(
      mode: .libraryText,
      condition: SyncCondition(cost: .unrestricted, syncOverCellular: false))

    await harness.store.fillIfEnabled(phases: phases)

    #expect(await requests.batches == [[5, 4, 3, 2, 1]])
    #expect(
      try await harness.database.documentIDsNeedingFileMetadataFetch(serverID: harness.serverID)
        .isEmpty)
    try await waitUntil(
      { StubDownloadURLProtocol.requests.count == 2 }, "the kept files were never requested")
    #expect(
      Set(StubDownloadURLProtocol.requests.compactMap(\.url?.path))
        == ["/documents/2/download", "/documents/2/thumb"])
    await harness.fileDownloader?.invalidate()
  }

  @Test("An interrupted fill resumes with what is missing, and an edited document is refetched")
  func resumesAndRefetches() async throws {
    let harness = try await harness(documents: 30, mode: "libraryText")
    let database = harness.database
    let serverID = harness.serverID
    let requests = Requests()
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      try await Self.record(ids, in: database, serverID: serverID)
      return Set(ids)
    }
    let backend = try #require(harness.session.backend)
    var checks = 0
    _ = try await backend.fillContents(
      scope: .library, progress: nil,
      hasRoom: {
        checks += 1
        return checks <= 1
      })

    _ = try await backend.fillContents(scope: .library)
    #expect(await requests.batches.last == [5, 4, 3, 2, 1])

    var edited = document(7)
    edited.modified = Self.modified.addingTimeInterval(10)
    try await database.upsertDocuments([edited], serverID: serverID)
    _ = try await backend.fillContents(scope: .library)
    #expect(await requests.batches.last == [7])
  }

  @Test("Calling the library's text fill off stops it before the next batch")
  func cancelLibraryContentFill() async throws {
    let harness = try await harness(
      documents: 60, mode: "libraryText", contentStore: contentStore())
    let requests = Requests()
    let (gate, release) = AsyncStream.makeStream(of: Void.self)
    harness.transient.onFetchContents = { ids in
      await requests.append(ids)
      for await _ in gate {}
      return Set(ids)
    }
    async let fill = harness.session.fillContents(scope: .library)
    #expect(try await firstBatch(of: requests)?.count == 25)

    harness.session.cancelLibraryContentFill()
    release.finish()

    #expect(await fill == false)
    #expect(await requests.batches.count == 1)
  }
}
