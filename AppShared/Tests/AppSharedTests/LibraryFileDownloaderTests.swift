import Common
import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

/// The window of library file downloads: what is queued, how a finished
/// task is filed, and what stops the queueing.
@Suite(.serialized)
@MainActor
struct LibraryFileDownloaderTests {
  private let server = UUID()

  private func doc(_ id: UInt) -> Document {
    Document(
      id: id, title: "d\(id)", created: Date(timeIntervalSince1970: 1000), tags: [],
      modified: Date(timeIntervalSince1970: 500), owner: .user(1))
  }

  private struct Fixture {
    let database: Database
    let store: ContentStore
    let reclaimer: ContentReclaimer
    let downloader: LibraryFileDownloader
    var failures: Failures
  }

  @MainActor
  final class Failures {
    var errors: [(UUID, any Error)] = []
  }

  /// The server's mode, read on every lookup, so a test can flip it while
  /// a download is in flight.
  @MainActor
  final class Mode {
    var isEntireLibrary = true
  }

  /// Holds the index write of a finished download until opened: the point
  /// a completion is at while it is being filed.
  actor HoldingIndex: FileIndex {
    private let base: any FileIndex
    private var holds = false
    private var held: CheckedContinuation<Void, Never>?
    private(set) var isHolding = false

    init(base: any FileIndex) { self.base = base }

    func hold() { holds = true }

    func open() {
      holds = false
      isHolding = false
      held?.resume()
      held = nil
    }

    func recordStore(
      _ key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?,
      checksum: String?, storedAt: Date, accessed: Bool
    ) async throws {
      if holds {
        isHolding = true
        await withCheckedContinuation { held = $0 }
      }
      try await base.recordStore(
        key, documentID: documentID, size: size, modified: modified, checksum: checksum,
        storedAt: storedAt, accessed: accessed)
    }

    func isFresh(_ key: ContentStore.Key, modified: Date) async throws -> Bool {
      try await base.isFresh(key, modified: modified)
    }
    func storedChecksum(_ key: ContentStore.Key) async throws -> String? {
      try await base.storedChecksum(key)
    }
    func recordAccess(_ key: ContentStore.Key, at date: Date) async throws {
      try await base.recordAccess(key, at: date)
    }
    func forget(_ key: ContentStore.Key) async throws { try await base.forget(key) }
  }

  /// - Parameter storedThumbnails: whether the documents' thumbnails are
  ///   already on the device, so only their archives are missing.
  private func makeFixture(
    documents: [UInt], storedThumbnails: Bool = true, isEntireLibrary: Bool = true,
    syncOverCellular: Bool = false,
    freeSpace: Int64 = 10_000_000_000, window: Int = 3, mode: Mode? = nil,
    index: ((ContentReclaimer) -> any FileIndex)? = nil,
    repositoryLookup: (@MainActor @Sendable () async throws -> any Repository)? = nil,
    repositoryTimeout: Duration = .seconds(10),
    backgroundEventsDeadline: Duration = .seconds(20),
    sessionCreated: ((URLSession) -> Void)? = nil
  ) async throws -> Fixture {
    let database = try Database.seeded(serverID: server, documents: documents.map(doc))
    if storedThumbnails {
      for id in documents {
        _ = try await database.recordFile(
          ContentStore.Key(serverID: server, versionID: id, kind: .thumbnail), documentID: id,
          size: 1, modified: nil, checksum: nil, storedAt: Date(), lastAccessedAt: nil)
      }
    }
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("LibraryFileDownloaderTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = try ContentStore(root: root)
    let reclaimer = ContentReclaimer(database: database, store: store)
    let repository = TransientRepository()
    let serverID = server
    let failures = Failures()
    let downloader = LibraryFileDownloader(
      database: database, store: store, index: index?(reclaimer) ?? reclaimer,
      suspension: DatabaseSuspensionController(),
      servers: { id in
        id == serverID
          ? LibraryDownloadServer(
            syncOverCellular: syncOverCellular,
            scope: mode?.isEntireLibrary ?? isEntireLibrary ? .library : .keptOffline,
            repository: { try await repositoryLookup?() ?? repository })
          : nil
      },
      allServerIDs: { [serverID] },
      identityName: { _ in nil },
      availableCapacity: { _ in freeSpace },
      window: window, displayInterval: .zero, repositoryTimeout: repositoryTimeout,
      backgroundEventsDeadline: backgroundEventsDeadline,
      makeSession: { delegate in
        let session = StubDownloadURLProtocol.makeSession(delegate: delegate)
        sessionCreated?(session)
        return session
      })
    downloader.onFailure = { id, error in failures.errors.append((id, error)) }
    return Fixture(
      database: database, store: store, reclaimer: reclaimer, downloader: downloader,
      failures: failures)
  }

  private func key(_ version: UInt) -> ContentStore.Key {
    ContentStore.Key(serverID: server, versionID: version, kind: .archive)
  }

  private func waitUntil(
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @MainActor () async throws -> Bool
  ) async throws {
    for _ in 0..<500 where try await !condition() {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try await condition(), sourceLocation: sourceLocation)
  }

  @Test("Queueing now goes past the window, on any link, and only for those documents")
  func queueNowPassesTheWindow() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1, 2, 3, 4, 5, 6], isEntireLibrary: false)
    for id: UInt in [1, 2, 3, 4, 5, 6] {
      try await fixture.database.setKeptOffline(serverID: server, documentID: id, kept: true)
    }

    let outcome = try await fixture.downloader.queueNow(
      serverID: server, documentIDs: [1, 2, 3, 4, 5])

    #expect(outcome == .queued(5))
    try await waitUntil { StubDownloadURLProtocol.requests.count == 5 }
    #expect(
      !StubDownloadURLProtocol.requests.compactMap(\.url?.path).contains("/documents/6/download"))
    #expect(
      StubDownloadURLProtocol.requests.allSatisfy {
        $0.allowsExpensiveNetworkAccess && $0.allowsConstrainedNetworkAccess
      })
    await fixture.downloader.invalidate()
  }

  @Test("Queueing now replaces a task waiting under the server's policy")
  func queueNowReplacesAWaitingTask() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1, 2, 3], window: 3)
    try await fixture.database.setKeptOffline(serverID: server, documentID: 2, kept: true)
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(3))

    let outcome = try await fixture.downloader.queueNow(serverID: server, documentIDs: [2])

    #expect(outcome == .queued(1))
    try await waitUntil {
      StubDownloadURLProtocol.requests.contains {
        $0.url?.path == "/documents/2/download" && $0.allowsExpensiveNetworkAccess
      }
    }
    await fixture.downloader.invalidate()
  }

  @Test("Queueing now replaces a waiting file while the document's other file downloads")
  func queueNowReplacesAFileBesideARunningOne() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    let isThumbnail: @Sendable (URLRequest) -> Bool = { $0.url?.path.hasSuffix("/thumb") == true }
    // Large enough that the session doesn't hold it back before counting it.
    StubDownloadURLProtocol.responder = { isThumbnail($0) ? (200, Data(count: 1 << 20)) : nil }
    StubDownloadURLProtocol.stalls = isThumbnail
    var session: URLSession?
    let fixture = try await makeFixture(
      documents: [1], storedThumbnails: false, isEntireLibrary: false,
      sessionCreated: { session = $0 })
    try await fixture.database.setKeptOffline(serverID: server, documentID: 1, kept: true)
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    let downloads = try #require(session)
    try await waitUntil {
      await downloads.allTasks.contains {
        $0.originalRequest.map(isThumbnail) == true && $0.countOfBytesReceived > 0
      }
    }

    let outcome = try await fixture.downloader.queueNow(serverID: server, documentIDs: [1])

    #expect(outcome == .queued(1))
    try await waitUntil {
      StubDownloadURLProtocol.requests.contains {
        $0.url?.path == "/documents/1/download" && $0.allowsExpensiveNetworkAccess
      }
    }
    #expect(StubDownloadURLProtocol.requests.filter(isThumbnail).count == 1)
    await fixture.downloader.invalidate()
  }

  @Test("Queueing now stops for low storage")
  func queueNowStopsForSpace() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1], isEntireLibrary: false, freeSpace: 0)
    try await fixture.database.setKeptOffline(serverID: server, documentID: 1, kept: true)

    let outcome = try await fixture.downloader.queueNow(serverID: server, documentIDs: [1])

    #expect(outcome == .pausedLowStorage)
    #expect(fixture.downloader.pausedLowStorage)
    await fixture.downloader.invalidate()
  }

  @Test("Queues up to the window, newest document first, with the server's network policy")
  func queuesTheWindow() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1, 2, 3, 4, 5], syncOverCellular: true)

    let outcome = try await fixture.downloader.refill(serverID: server)

    #expect(outcome == .queued(3))
    #expect(fixture.downloader.inFlight[server] == 3)
    try await waitUntil { StubDownloadURLProtocol.requests.count == 3 }
    let paths = StubDownloadURLProtocol.requests.compactMap(\.url?.path)
    #expect(
      Set(paths) == ["/documents/5/download", "/documents/4/download", "/documents/3/download"])
    let request = try #require(StubDownloadURLProtocol.requests.first)
    #expect(request.allowsExpensiveNetworkAccess)
    #expect(!request.allowsConstrainedNetworkAccess)

    // The in-flight tasks are skipped, and the window is full.
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(0))
    #expect(fixture.downloader.inFlight[server] == 3)
    await fixture.downloader.invalidate()
  }

  @Test("A finished download lands in the store with its row, and the window refills")
  func storesAndRefills() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { request in
      request.url?.path.contains("/documents/2/") == true ? nil : (200, Data("PDF".utf8))
    }
    let fixture = try await makeFixture(documents: [1, 2, 3], window: 1)

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))

    // 3 finishes and is filed; the refill queues 2, which never finishes.
    try await waitUntil { fixture.store.exists(self.key(3)) }
    try await waitUntil {
      try await fixture.database.libraryFileProgress(serverID: self.server, scope: .library)
        .downloadedFiles == 1
    }
    let progress = try await fixture.database.libraryFileProgress(serverID: server, scope: .library)
    #expect(
      progress
        == LibraryFileProgress(
          totalDocuments: 3, downloadedFiles: 1,
          downloadedBytes: try #require(fixture.store.size(of: key(3)))))
    #expect(try await fixture.reclaimer.isFresh(key(3), modified: doc(3).modified!))
    try await waitUntil { StubDownloadURLProtocol.requests.count == 2 }
    #expect(StubDownloadURLProtocol.requests.last?.url?.path == "/documents/2/download")
    try await waitUntil { fixture.downloader.inFlight[self.server] == 1 }
    #expect(fixture.failures.errors.isEmpty)
    await fixture.downloader.invalidate()
  }

  @Test("A failed download is reported, not stored, and left alone for a while")
  func failureIsReported() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in (403, Data()) }
    let fixture = try await makeFixture(documents: [1], window: 2)

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))

    try await waitUntil { fixture.failures.errors.count == 1 }
    #expect(fixture.failures.errors.first?.0 == server)
    #expect(fixture.failures.errors.first?.1 is RequestError)
    #expect(!fixture.store.exists(key(1)))
    try await waitUntil { (fixture.downloader.inFlight[self.server] ?? 0) == 0 }
    // The refill after the failure does not queue it again.
    #expect(StubDownloadURLProtocol.requests.count == 1)
    #expect(try await fixture.downloader.refill(serverID: server) == .complete)
    await fixture.downloader.invalidate()
  }

  @Test("Low free space pauses the queueing until space is back")
  func lowStoragePauses() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1], freeSpace: 1)

    #expect(try await fixture.downloader.refill(serverID: server) == .pausedLowStorage)
    #expect(fixture.downloader.pausedLowStorage)
    #expect(StubDownloadURLProtocol.requests.isEmpty)

    let roomy = try await makeFixture(documents: [1])
    #expect(try await roomy.downloader.refill(serverID: server) == .queued(1))
    #expect(!roomy.downloader.pausedLowStorage)
    await fixture.downloader.invalidate()
    await roomy.downloader.invalidate()
  }

  @Test("Low free space does not pause a server with nothing to queue")
  func lowStorageWithNothingToQueue() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    // Recently browsed with nothing kept: the scope is empty.
    let fixture = try await makeFixture(documents: [1], isEntireLibrary: false, freeSpace: 1)

    #expect(try await fixture.downloader.refill(serverID: server) == .complete)
    #expect(!fixture.downloader.pausedLowStorage)
    #expect(StubDownloadURLProtocol.requests.isEmpty)
    await fixture.downloader.invalidate()
  }

  @Test("A server outside Entire library queues only its kept documents; an unknown one nothing")
  func keptDocumentsOutsideTheLibrary() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1, 2, 3], isEntireLibrary: false)

    #expect(try await fixture.downloader.refill(serverID: server) == .complete)
    #expect(try await fixture.downloader.refill(serverID: UUID()) == .complete)
    #expect(StubDownloadURLProtocol.requests.isEmpty)

    try await fixture.database.setKeptOffline(serverID: server, documentID: 2, kept: true)
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    try await waitUntil { StubDownloadURLProtocol.requests.count == 1 }
    #expect(StubDownloadURLProtocol.requests.first?.url?.path == "/documents/2/download")
    #expect(fixture.downloader.inFlight[server] == 1)
    await fixture.downloader.invalidate()
  }

  @Test("A kept view's member is downloaded once and kept, outside Entire library")
  func keptViewMemberIsStored() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in (200, Data("PDF".utf8)) }
    let fixture = try await makeFixture(documents: [1, 2], isEntireLibrary: false)
    try await fixture.database.keepOfflineView(serverID: server, savedViewID: 7)
    try await fixture.database.replaceKeptOfflineViewMembers(
      serverID: server, savedViewID: 7, documentIDs: [2])

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))

    try await waitUntil { fixture.store.exists(self.key(2)) }
    // The count in flight drops before the row is written.
    try await waitUntil {
      try await fixture.database.libraryFileProgress(serverID: self.server, scope: .keptOffline)
        .downloadedFiles == 1
    }
    // The fixture seeds thumbnails, so only the archive; nothing queues it
    // again.
    #expect(try await fixture.downloader.refill(serverID: server) == .complete)
    #expect(StubDownloadURLProtocol.requests.count == 1)
    await fixture.downloader.invalidate()
  }

  @Test("Cancelling a server calls off its tasks only")
  func cancelIsScoped() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1, 2], window: 2)
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(2))

    await fixture.downloader.cancel(serverID: UUID())
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(0))
    await fixture.downloader.cancel(serverID: server)
    #expect(fixture.downloader.inFlight[server] == nil)
    // The cancellations complete the tasks, and the server is still in
    // Entire library, so the refill behind them queues the files again.
    try await waitUntil { StubDownloadURLProtocol.requests.count == 4 }
    try await waitUntil { fixture.downloader.inFlight[self.server] == 2 }
    await fixture.downloader.invalidate()
  }

  @Test("Cancelling every download leaves the files missing until the next pass")
  func cancelAllDoesNotRefill() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1, 2], window: 2)
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(2))
    try await waitUntil { StubDownloadURLProtocol.requests.count == 2 }

    await fixture.downloader.cancelAll()

    try await Task.sleep(for: .milliseconds(200))
    #expect(StubDownloadURLProtocol.requests.count == 2)
    #expect(fixture.downloader.inFlight[server] == nil)
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(2))
    await fixture.downloader.invalidate()
  }

  @Test("One server's downloads can be called off without a refill")
  func cancelWithoutRefill() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1])
    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    try await waitUntil { StubDownloadURLProtocol.requests.count == 1 }

    await fixture.downloader.cancel(serverID: server, refilling: false)

    try await Task.sleep(for: .milliseconds(200))
    #expect(StubDownloadURLProtocol.requests.count == 1)
    await fixture.downloader.invalidate()
  }

  @Test("The background events completion runs once the completions' refills are done")
  func backgroundEventsCompletion() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1])
    let called = Failures()
    fixture.downloader.backgroundEventsCompletion = {
      called.errors.append((UUID(), CancellationError()))
    }

    await fixture.downloader.backgroundEventsDidFinish()

    #expect(called.errors.count == 1)
    #expect(fixture.downloader.backgroundEventsCompletion == nil)
    await fixture.downloader.invalidate()
  }

  @Test("Refills asked for at once queue one window between them")
  func concurrentRefillsShareTheWindow() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1, 2, 3, 4, 5])

    async let first = fixture.downloader.refill(serverID: server)
    async let second = fixture.downloader.refill(serverID: server)
    _ = try await (first, second)

    try await waitUntil { StubDownloadURLProtocol.requests.count == 3 }
    try await Task.sleep(for: .milliseconds(100))
    #expect(StubDownloadURLProtocol.requests.count == 3)
    #expect(Set(StubDownloadURLProtocol.requests.compactMap(\.url?.path)).count == 3)
    #expect(fixture.downloader.inFlight[server] == 3)
    await fixture.downloader.invalidate()
  }

  /// A fixture whose index holds the next write until opened.
  private func holdingFixture(documents: [UInt]) async throws -> (Fixture, HoldingIndex) {
    var holding: HoldingIndex?
    let fixture = try await makeFixture(
      documents: documents,
      index: { base in
        let index = HoldingIndex(base: base)
        holding = index
        return index
      })
    let index = try #require(holding)
    await index.hold()
    return (fixture, index)
  }

  @Test("The background events completion waits for a completion still being filed")
  func backgroundEventsWaitForTheFiling() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in (200, Data("PDF".utf8)) }
    let (fixture, index) = try await holdingFixture(documents: [1])
    let called = Failures()
    fixture.downloader.backgroundEventsCompletion = {
      called.errors.append((UUID(), CancellationError()))
    }

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    try await waitUntil { await index.isHolding }
    let events = Task { await fixture.downloader.backgroundEventsDidFinish() }
    try await Task.sleep(for: .milliseconds(50))
    #expect(called.errors.isEmpty)

    await index.open()
    await events.value
    #expect(called.errors.count == 1)
    #expect(
      try await fixture.database.libraryFileProgress(serverID: server, scope: .library)
        .downloadedFiles == 1)
    await fixture.downloader.invalidate()
  }

  @Test("Cancelling waits for a completion still being filed")
  func cancelWaitsForTheFiling() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in (200, Data("PDF".utf8)) }
    let (fixture, index) = try await holdingFixture(documents: [1])

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    try await waitUntil { await index.isHolding }
    var cancelled = false
    let cancel = Task {
      await fixture.downloader.cancel(serverID: self.server)
      cancelled = true
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!cancelled)

    // Filed before cancel returns, so a reclaim behind it finds the row.
    await index.open()
    await cancel.value
    #expect(
      try await fixture.database.libraryFileProgress(serverID: server, scope: .library)
        .downloadedFiles == 1)
    await fixture.downloader.invalidate()
  }

  @Test("A download finishing after its server left Entire library drops its file")
  func unwantedFileIsDropped() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    let respond = DispatchSemaphore(value: 0)
    StubDownloadURLProtocol.responder = { _ in
      respond.wait()
      return (200, Data("PDF".utf8))
    }
    let mode = Mode()
    let fixture = try await makeFixture(documents: [1], mode: mode)

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    try await waitUntil { StubDownloadURLProtocol.requests.count == 1 }
    mode.isEntireLibrary = false
    respond.signal()

    try await waitUntil { (fixture.downloader.inFlight[self.server] ?? 0) == 0 }
    // The count drops before the filing asks whether the file is still wanted,
    // so the file goes a moment later.
    try await waitUntil { !fixture.store.exists(self.key(1)) }
    #expect(
      try await fixture.database.libraryFileProgress(serverID: server, scope: .library)
        .downloadedFiles == 0)
    await fixture.downloader.invalidate()
  }

  @Test("A background launch's handler is called at the deadline if the filing is stuck")
  func backgroundEventsDeadline() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in (200, Data("PDF".utf8)) }
    var holding: HoldingIndex?
    let fixture = try await makeFixture(
      documents: [1],
      index: { base in
        let index = HoldingIndex(base: base)
        holding = index
        return index
      },
      backgroundEventsDeadline: .milliseconds(100))
    let index = try #require(holding)
    await index.hold()
    let called = Failures()
    fixture.downloader.backgroundEventsCompletion = {
      called.errors.append((UUID(), CancellationError()))
    }

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    try await waitUntil { await index.isHolding }
    let events = Task { await fixture.downloader.backgroundEventsDidFinish() }

    try await waitUntil { called.errors.count == 1 }
    await index.open()
    await events.value
    // Once only, though the loop got there too.
    #expect(called.errors.count == 1)
    await fixture.downloader.invalidate()
  }

  @Test("A refill whose repository never comes gives up, and the events behind it go on")
  func repositoryTimeout() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(
      documents: [1],
      repositoryLookup: {
        try await Task.sleep(for: .seconds(60))
        return TransientRepository()
      },
      repositoryTimeout: .milliseconds(50))

    await #expect(throws: TimeoutError.self) {
      try await fixture.downloader.refill(serverID: self.server)
    }
    await fixture.downloader.cancel(serverID: server)
    #expect(StubDownloadURLProtocol.requests.isEmpty)
    await fixture.downloader.invalidate()
  }

  @Test("A missing thumbnail downloads with the archive, where the image cache reads it")
  func thumbnailRidesAlong() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { request in
      (200, Data((request.url?.path.hasSuffix("/thumb") == true ? "IMG" : "PDF").utf8))
    }
    let fixture = try await makeFixture(documents: [1, 2], storedThumbnails: false, window: 1)

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    #expect(fixture.downloader.inFlight[server] == 1)

    let thumbnail = ContentStore.Key(serverID: server, versionID: 2, kind: .thumbnail)
    try await waitUntil { try await fixture.database.storedFile(thumbnail) != nil }
    try await waitUntil { try await fixture.database.storedFile(self.key(2)) != nil }
    let cache = ContentStoreDataCache(store: fixture.store, index: fixture.reclaimer)
    let imageID = ThumbnailImageID.make(serverID: server, document: doc(2))
    #expect(cache.cachedData(for: imageID) == Data("IMG".utf8))
    #expect(
      Set(StubDownloadURLProtocol.requests.prefix(2).compactMap(\.url?.path))
        == ["/documents/2/download", "/documents/2/thumb"])
    await fixture.downloader.invalidate()
  }

  @Test("A document with its archive but no thumbnail queues the thumbnail only")
  func thumbnailOnly() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let fixture = try await makeFixture(documents: [1], storedThumbnails: false)
    try await fixture.reclaimer.recordStore(
      key(1), documentID: 1, size: 3, modified: doc(1).modified, checksum: nil,
      storedAt: Date(), accessed: false)

    #expect(try await fixture.downloader.refill(serverID: server) == .queued(1))
    try await waitUntil { StubDownloadURLProtocol.requests.count == 1 }
    #expect(StubDownloadURLProtocol.requests.first?.url?.path == "/documents/1/thumb")
    await fixture.downloader.invalidate()
  }
}
