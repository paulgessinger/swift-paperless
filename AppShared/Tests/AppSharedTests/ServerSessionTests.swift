import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite
struct ServerSessionTests {
  @Test("A successful element sync writes the elements to the database and records no failure")
  func syncElementsWritesDatabase() async throws {
    let harness = try await StoreHarness.make()
    harness.transient.addUser(StoreHarness.user)
    try harness.transient.login(userId: StoreHarness.user.id)
    let created = try await harness.transient.create(
      tag: ProtoTag(name: "Receipts", color: tagColor))

    try await harness.session.syncElements()

    let tags = try await harness.database.elements(TagRecord.self, serverID: harness.serverID)
    #expect(tags.map(\.id) == [created.id])
    #expect(harness.session.syncFailures.isEmpty)
    await harness.fileDownloader?.invalidate()
  }

  @Test("A ui_settings failure is recorded on its own site and does not fail the element sync")
  func uiSettingsFailureIsNotFatal() async throws {
    let harness = try await StoreHarness.make()
    // No user logged in: `uiSettings()` throws, the element collections don't.
    _ = try await harness.transient.create(tag: ProtoTag(name: "Receipts", color: tagColor))

    try await harness.session.syncElements()

    #expect(harness.session.syncFailures.map(\.site) == [.uiSettings])
    let tags = try await harness.database.elements(TagRecord.self, serverID: harness.serverID)
    #expect(tags.count == 1)
  }

  // The transient repository reports every backend feature as supported, so it
  // stands in for a backend that gates `/api/config/` on the permission.
  @Test("Server configuration is fetched only when the user may view it")
  func serverConfigurationFollowsPermission() async throws {
    for canView in [true, false] {
      let harness = try await StoreHarness.make()
      harness.transient.addUser(StoreHarness.user)
      try harness.transient.login(userId: StoreHarness.user.id)
      harness.transient.set(permissions: .full { $0.set(.view, to: canView, for: .appConfig) })

      try await harness.session.syncElements()

      let config = try await harness.database.serverConfiguration(serverID: harness.serverID)
      #expect((config != nil) == canView)
      #expect(harness.session.syncFailures.isEmpty)
    }
  }

  // Driven through the database rather than `reconcileDocuments()`, so the
  // stamp is a known value.
  @Test(
    "The offline status shows the persisted last-refreshed stamp, and follows it when it changes")
  func storeShowsPersistedLastRefreshed() async throws {
    let harness = try await StoreHarness.make()
    let status = try #require(harness.store.makeOfflineStatus())
    #expect(status.lastRefreshedAt == nil)

    let first = Date(timeIntervalSince1970: 1_700_000_000)
    try await harness.database.setLastRefreshedAt(first, serverID: harness.serverID)
    try await waitUntil({ status.lastRefreshedAt == first }, "status never saw the stamp")

    try await harness.database.clearCache()
    try await waitUntil({ status.lastRefreshedAt == nil }, "status never saw the reset")
  }

  // MARK: - Background work

  /// A controller that starts in the background and records what reaches the
  /// writer and iOS.
  private func recordingSuspension() -> (DatabaseSuspensionController, () -> [String]) {
    final class Box { var calls: [String] = [] }
    let box = Box()
    let controller = DatabaseSuspensionController(
      isInBackground: true,
      suspend: { box.calls.append("suspend") },
      resume: { box.calls.append("resume") },
      requestTime: { _ in
        box.calls.append("requestTime")
        return { box.calls.append("releaseTime") }
      })
    return (controller, { box.calls })
  }

  @Test("A sync step in the background opens the writer for itself, and closes it when done")
  func syncStepIsBackgroundWork() async throws {
    let (suspension, calls) = recordingSuspension()
    let harness = try await StoreHarness.make(suspension: suspension)

    try await harness.session.syncElements()

    #expect(calls() == ["resume", "requestTime", "suspend", "releaseTime"])
  }

  @Test("Callers joining a step in flight don't count it twice")
  func joinedStepCountsOnce() async throws {
    let (suspension, calls) = recordingSuspension()
    let harness = try await StoreHarness.make(suspension: suspension)

    async let first: Void = harness.session.syncElements()
    async let second: Void = harness.session.syncElements()
    _ = try await (first, second)

    #expect(calls() == ["resume", "requestTime", "suspend", "releaseTime"])
  }

  // The handoff from `DocumentStore.sync()` to its reconcile.
  @Test("A step that starts after the previous one ended opens the writer again")
  func consecutiveStepsEachOpenTheWriter() async throws {
    let (suspension, calls) = recordingSuspension()
    let harness = try await StoreHarness.make(suspension: suspension)

    try await harness.session.syncElements()
    await harness.session.reconcileDocuments(force: true)

    let pass = ["resume", "requestTime", "suspend", "releaseTime"]
    #expect(calls() == pass + pass)
  }

  @Test("The stack hands background-time expiry to its sessions")
  func expiryCancelsSessionWork() async throws {
    let (suspension, _) = recordingSuspension()
    let stack = AppStack(database: try Database.inMemory(), suspension: suspension)
    let session = stack.sessionRegistry.session(for: UUID())
    #expect(suspension.onExpire != nil)

    // Nothing in flight: cancelling is harmless and the session stays usable.
    suspension.expire()
    session.cancelWork()
    #expect(session.syncFailures.isEmpty)
  }

  @Test("A session whose work was called off runs its next step normally")
  func cancelledSessionKeepsWorking() async throws {
    let harness = try await StoreHarness.make()
    _ = try await harness.transient.create(tag: ProtoTag(name: "Receipts", color: tagColor))

    harness.session.cancelWork()
    try await harness.session.syncElements()

    let tags = try await harness.database.elements(TagRecord.self, serverID: harness.serverID)
    #expect(tags.count == 1)
  }

  // MARK: - Cancellation between phases

  /// Records the transient repository's reads, and holds the first document
  /// fetch until released.
  @MainActor
  private final class Traffic {
    var calls: [String] = []
    var fetchReached = false
    var released = false

    func hook(_ name: String) async {
      calls.append(name)
      guard name == "fetch", !fetchReached else { return }
      fetchReached = true
      while !released, !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(2))
      }
    }
  }

  /// A harness whose server fills its entire library, with one document whose
  /// details are still missing, so a completed library fill is followed by a
  /// detail fill.
  private func fillingHarness(
    _ traffic: Traffic,
    fileDownloader: ((Database, UUID, any Repository) -> LibraryFileDownloader)? = nil
  ) async throws -> (
    StoreHarness, StoredConnection
  ) {
    var document = document(1)
    document.modified = Date(timeIntervalSince1970: 500)
    let harness = try await StoreHarness.make(
      documents: [document], fileDownloader: fileDownloader)
    try harness.database.upsertConnection(
      ConnectionRecord(
        id: harness.serverID,
        url: URL(string: "https://paperless.example.com/api/")!,
        user: .init(id: 1, isSuperUser: true, username: "preview"),
        offlineBrowsingMode: "entireLibrary"))
    harness.transient.onRequest = { name in await traffic.hook(name) }
    let stored = StoredConnection(
      id: harness.serverID, url: URL(string: "https://paperless.example.com/api/")!,
      extraHeaders: [], user: StoreHarness.user)
    return (harness, stored)
  }

  @Test("A full pass runs the detail fill after the library fill")
  func passRunsDetailFillAfterLibraryFill() async throws {
    let traffic = Traffic()
    let (harness, stored) = try await fillingHarness(traffic)
    traffic.released = true

    await harness.session.sync(stored: stored, phases: [.fill, .details])

    #expect(traffic.calls.contains("fetch"))
    #expect(traffic.calls.contains("notes") || traffic.calls.contains("metadata"))
  }

  @Test("A full pass queues the files after the detail fill and records the step")
  func passQueuesTheFilesAfterTheDetailFill() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let traffic = Traffic()
    let (harness, stored) = try await fillingHarness(
      traffic, fileDownloader: StoreHarness.stubbedDownloader)
    traffic.released = true

    await SyncRunContext.$current.withValue(SyncRunContext(trigger: .sweep)) {
      await harness.session.sync(stored: stored, phases: [.fill, .details, .libraryFiles])
    }

    let rows = try await closedRows(harness.database, count: 4)
    #expect(rows.map(\.step) == ["fileFill", "detailFill", "libraryFill", "connection"])
    #expect(rows.first?.outcome == "ok")
    #expect(rows.first?.succeeded == 1)
    try await waitUntil(
      { StubDownloadURLProtocol.requests.count == 2 }, "the files were never requested")
    #expect(
      Set(StubDownloadURLProtocol.requests.compactMap(\.url?.path))
        == ["/documents/1/download", "/documents/1/thumb"])
    #expect(harness.session.syncActivities.map(\.stage) == [.fileDownload])
    #expect(harness.session.syncFailures.isEmpty)
    await harness.fileDownloader?.invalidate()
  }

  @Test(
    "A session without a downloader skips the files; a Recently browsed server queues its kept documents"
  )
  func filesStepWithoutADownloaderAndOutsideTheLibrary() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let traffic = Traffic()
    let (harness, stored) = try await fillingHarness(traffic)
    traffic.released = true
    await harness.session.sync(stored: stored, phases: [.libraryFiles])
    let rows = try await closedRows(harness.database, count: 1)
    #expect(rows.map(\.step) == ["connection"])

    var kept = document(2)
    kept.modified = Date(timeIntervalSince1970: 2000)
    let browsing = try await StoreHarness.make(
      documents: [document(1), kept], fileDownloader: StoreHarness.stubbedDownloader)
    #expect(await browsing.session.fillFiles(scope: .keptOffline))
    #expect(StubDownloadURLProtocol.requests.isEmpty)
    #expect(browsing.session.syncActivities.isEmpty)

    try await browsing.database.setKeptOffline(
      serverID: browsing.serverID, documentID: 2, kept: true)
    #expect(await browsing.session.fillFiles(scope: .keptOffline))
    try await waitUntil(
      { StubDownloadURLProtocol.requests.count == 2 }, "the kept files were never requested")
    #expect(
      Set(StubDownloadURLProtocol.requests.compactMap(\.url?.path))
        == ["/documents/2/download", "/documents/2/thumb"])
    try await waitUntil(
      { browsing.session.syncActivities.map(\.stage) == [.fileDownload] },
      "the download row never showed")
    await browsing.fileDownloader?.invalidate()
  }

  @Test(
    "The reconcile fetches a kept document's missing row, queues its file, and releases one the server lost"
  )
  func reconcileHydratesAndReleasesKeptDocuments() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let harness = try await StoreHarness.make(
      documents: [document(1)], fileDownloader: StoreHarness.stubbedDownloader)
    // Document 2 is older than the delta's baseline (document 1), so only the
    // kept-offline sweep fetches its row.
    for (id, modified): (UInt, TimeInterval) in [(1, 500), (2, 100)] {
      var document = document(id)
      document.modified = Date(timeIntervalSince1970: modified)
      _ = try await harness.transient.update(document: document)
    }
    for id: UInt in [1, 2, 3] {
      try await harness.database.setKeptOffline(
        serverID: harness.serverID, documentID: id, kept: true)
    }
    let stored = StoredConnection(
      id: harness.serverID, url: URL(string: "https://paperless.example.com/api/")!,
      extraHeaders: [], user: StoreHarness.user)

    await harness.session.sync(stored: stored, phases: [.reconcile])

    #expect(try await harness.database.document(serverID: harness.serverID, id: 2) != nil)
    #expect(try await harness.database.keptOfflineIDs(serverID: harness.serverID) == [1, 2])
    #expect(harness.session.syncFailures.isEmpty)
    // Both kept documents are missing their archive and thumbnail; the
    // hydration queued them.
    try await waitUntil(
      { StubDownloadURLProtocol.requests.count == 4 }, "the kept files were never requested")
    await harness.fileDownloader?.invalidate()
  }

  /// A saved view matching titles that contain `title`, on the server and in
  /// the cache.
  private func savedView(
    _ harness: StoreHarness, title: String, name: String = "kept"
  ) async throws -> SavedView {
    let view = try await harness.transient.create(
      savedView: ProtoSavedView(
        name: name,
        filterRules: [try #require(FilterRule(ruleType: .title, value: .string(value: title)))]))
    try await harness.database.upsertElement(
      view, of: SavedViewRecord.self, serverID: harness.serverID)
    return view
  }

  private func titled(_ id: UInt, _ title: String) -> Document {
    var document = document(id)
    document.title = title
    document.modified = Date(timeIntervalSince1970: 500)
    return document
  }

  @Test("The reconcile re-syncs a kept view, fetches its members' rows and queues their files")
  func reconcileSyncsKeptViews() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    // 1 is cached, 2 only on the server, 3 does not match.
    let harness = try await StoreHarness.make(
      documents: [titled(1, "invoice a"), titled(3, "other")],
      fileDownloader: StoreHarness.stubbedDownloader)
    for document in [titled(1, "invoice a"), titled(2, "invoice b"), titled(3, "other")] {
      _ = try await harness.transient.update(document: document)
    }
    let view = try await savedView(harness, title: "invoice")
    let key = QueryKey(serverID: harness.serverID, filter: FilterState(savedView: view))
    try await harness.database.keepOfflineView(serverID: harness.serverID, savedViewID: view.id)
    let stored = StoredConnection(
      id: harness.serverID, url: URL(string: "https://paperless.example.com/api/")!,
      extraHeaders: [], user: StoreHarness.user)

    await harness.session.sync(stored: stored, phases: [.reconcile])

    let listed = try await harness.database.queryDocuments(
      queryKey: key, serverID: harness.serverID, limit: 10)
    #expect(Set(listed.map(\.id)) == [1, 2])
    #expect(listed.allSatisfy { $0.document != nil })
    for id: UInt in [1, 2] {
      #expect(try await harness.database.isKept(serverID: harness.serverID, documentID: id))
    }
    #expect(try await !harness.database.isKept(serverID: harness.serverID, documentID: 3))
    #expect(harness.session.syncFailures.isEmpty)
    // Both members are missing their archive and thumbnail.
    try await waitUntil(
      { StubDownloadURLProtocol.requests.count == 4 }, "the members' files were never requested")
    #expect(
      Set(StubDownloadURLProtocol.requests.compactMap(\.url?.path)).isDisjoint(with: [
        "/documents/3/download", "/documents/3/thumb",
      ]))
    await harness.fileDownloader?.invalidate()
  }

  @Test("An edited kept view's members follow it at the next reconcile; a deleted one is released")
  func keptViewsFollowTheServer() async throws {
    let harness = try await StoreHarness.make()
    for document in [titled(1, "invoice a"), titled(2, "bill b")] {
      _ = try await harness.transient.update(document: document)
    }
    let edited = try await savedView(harness, title: "invoice", name: "edited")
    let deleted = try await savedView(harness, title: "bill", name: "deleted")
    for view in [edited, deleted] {
      try await harness.database.keepOfflineView(
        serverID: harness.serverID, savedViewID: view.id)
    }
    let stored = StoredConnection(
      id: harness.serverID, url: URL(string: "https://paperless.example.com/api/")!,
      extraHeaders: [], user: StoreHarness.user)
    await harness.session.sync(stored: stored, phases: [.reconcile])
    #expect(try await harness.database.isKept(serverID: harness.serverID, documentID: 1))

    var changed = edited
    changed.filterRules = [
      try #require(FilterRule(ruleType: .title, value: .string(value: "bill")))
    ]
    _ = try await harness.transient.update(savedView: changed)
    try await harness.transient.delete(savedView: deleted)
    await harness.session.sync(stored: stored, phases: [.elements, .reconcile])

    let kept = try await harness.database.keptOfflineViews(serverID: harness.serverID)
    #expect(kept.map(\.savedViewID) == [edited.id])
    #expect(try await !harness.database.isKept(serverID: harness.serverID, documentID: 1))
    #expect(try await harness.database.isKept(serverID: harness.serverID, documentID: 2))
    #expect(
      try await harness.database.keptOfflineViewProgress(serverID: harness.serverID)[edited.id]?
        .totalDocuments == 1)
  }

  @Test("A pass called off during the library fill never starts the detail fill")
  func cancelledPassStartsNoFurtherPhase() async throws {
    let traffic = Traffic()
    let (harness, stored) = try await fillingHarness(traffic)

    let pass = Task { await harness.session.sync(stored: stored, phases: [.fill, .details]) }
    try await waitUntil({ traffic.fetchReached }, "library fill never reached the network")
    harness.session.cancelWork()
    traffic.released = true
    await pass.value

    #expect(!traffic.calls.contains("notes"))
    #expect(!traffic.calls.contains("metadata"))

    // The record says so too: the library fill was called off, and no detail
    // fill row exists. The end write lands in its own task, so wait for it.
    let rows = try await closedRows(harness.database, count: 2)
    #expect(rows.map(\.step) == ["libraryFill", "connection"])
    #expect(rows.first?.outcome == "cancelled")
  }

  // MARK: - Sync run record

  /// The record once `count` rows are closed, newest first.
  private func closedRows(_ database: Database, count: Int) async throws -> [SyncRunEntry] {
    var rows: [SyncRunEntry] = []
    let deadline = ContinuousClock.now + .seconds(5)
    repeat {
      rows = try await database.syncRuns()
      if rows.count == count, rows.allSatisfy({ !$0.isOpen }) { return rows }
      try await Task.sleep(for: .milliseconds(2))
    } while ContinuousClock.now < deadline
    Issue.record("expected \(count) closed rows, have \(rows)")
    return rows
  }

  @Test("A pass records one row per step under one run")
  func passRecordsItsSteps() async throws {
    let traffic = Traffic()
    let (harness, stored) = try await fillingHarness(traffic)
    traffic.released = true

    await SyncRunContext.$current.withValue(SyncRunContext(trigger: .sweep)) {
      await harness.session.sync(stored: stored, phases: [.fill, .details])
    }

    let rows = try await closedRows(harness.database, count: 3)
    #expect(rows.map(\.step) == ["detailFill", "libraryFill", "connection"])
    #expect(rows.map(\.outcome) == ["ok", "ok", "ok"])
    #expect(Set(rows.map(\.trigger)) == ["sweep"])
    #expect(Set(rows.map(\.runID)).count == 1)
    #expect(Set(rows.map(\.serverID)) == [harness.serverID])
  }

  @Test("An element sync with a failed ui_settings fetch is recorded as partial")
  func partialElementSyncIsRecorded() async throws {
    let harness = try await StoreHarness.make()
    // No user logged in: `uiSettings()` throws, the element collections don't.

    try await harness.session.syncElements()

    let rows = try await closedRows(harness.database, count: 1)
    #expect(rows.first?.step == "elements")
    #expect(rows.first?.outcome == "partial")
    // No context set by the caller.
    #expect(rows.first?.trigger == "unattributed")
    #expect(rows.first?.message?.hasPrefix("uiSettings: ") == true)
  }

  @Test("The store's sync records its element sync and reconcile under one run")
  func storeSyncRecordsOneRun() async throws {
    let harness = try await StoreHarness.make()
    harness.transient.addUser(StoreHarness.user)
    try harness.transient.login(userId: StoreHarness.user.id)

    try await harness.store.sync(userInitiated: true)

    let rows = try await closedRows(harness.database, count: 2)
    #expect(Set(rows.map(\.step)) == ["elements", "reconcile"])
    #expect(Set(rows.map(\.trigger)) == ["userInitiated"])
    #expect(Set(rows.map(\.runID)).count == 1)
  }
}
