import CommonTestSupport
import DataModel
import Foundation
import Persistence
import Testing

@testable import AppShared

@Suite("Import activity")
struct ImportActivityTests {
  private let server = UUID()
  private let other = UUID()
  private let now = Date(timeIntervalSinceReferenceDate: 10_000)

  private func pending(
    _ state: PendingImportRecord.State, at offset: TimeInterval = 0, server: UUID? = nil,
    _ configure: (inout PendingImportRecord) -> Void = { _ in }
  ) -> PendingImport {
    let stamp = now.addingTimeInterval(offset)
    var record = PendingImportRecord(
      serverId: server ?? self.server, origin: .app, createdAt: stamp)
    record.state = state
    record.queuedAt = stamp
    record.acceptedAt = stamp
    record.finishedAt = stamp
    configure(&record)
    return PendingImport(record: record, files: [])
  }

  private func task(_ id: UInt, _ status: TaskStatus, uuid: UUID = UUID(), duplicate: UInt? = nil)
    -> PaperlessTask
  {
    PaperlessTask(
      id: id, taskId: uuid, dateCreated: now, type: "file", status: status, acknowledged: false,
      duplicateDocumentId: duplicate)
  }

  @Test("Imports are grouped by what they wait for")
  func sections() {
    let uploading = pending(.uploading, at: -5)
    let queuedFirst = pending(.queued, at: -30)
    let queuedLater = pending(.queued, at: -10)
    let parked = pending(.queued) { $0.errorKind = .unauthorized }
    let failed = pending(.failed) { $0.errorKind = .http }
    let duplicate = pending(.rejected) {
      $0.errorKind = .duplicate
      $0.duplicateOf = 40
    }
    let rejected = pending(.rejected) { $0.errorKind = .processing }
    let draft = pending(.draft) { $0.origin = .shareExtension }
    let processing = pending(.accepted, at: -60)
    let unconfirmed = pending(.accepted, at: -ImportTaskReconciler.unconfirmedAfter)
    let older = pending(.consumed, at: -100)
    let newer = pending(.consumed, at: -1)
    let progress = ImportUploadEngine.Progress(
      importID: uploading.id, serverID: server, sentBytes: 5, totalBytes: 10)

    let snapshot = ImportActivitySnapshot(
      imports: [
        queuedLater, uploading, queuedFirst, parked, failed, duplicate, rejected, draft,
        processing, unconfirmed, older, newer,
      ], progress: [uploading.id: progress], now: now)

    func ids(_ section: ImportActivitySnapshot.Section) -> [UUID] {
      snapshot[section].map(\.id)
    }
    #expect(ids(.uploading) == [uploading.id, queuedFirst.id, queuedLater.id])
    #expect(snapshot[.uploading][0].progress == progress)
    #expect(
      Set(ids(.needsAttention)) == [
        parked.id, failed.id, duplicate.id, rejected.id, unconfirmed.id,
      ]
    )
    let attention = Dictionary(
      uniqueKeysWithValues: snapshot[.needsAttention].map { ($0.id, $0.attention) })
    #expect(attention[parked.id] == .signIn)
    #expect(attention[failed.id] == .failed)
    #expect(attention[duplicate.id] == .duplicate(of: 40))
    #expect(attention[rejected.id] == .rejected)
    #expect(attention[unconfirmed.id] == .unconfirmed)
    #expect(ids(.drafts) == [draft.id])
    #expect(snapshot[.drafts][0].isLeftByShareExtension)
    #expect(ids(.processing) == [processing.id])
    #expect(ids(.recent) == [newer.id, older.id])
  }

  @Test("A server that wants a sign-in moves its queued imports to needs attention")
  func signIn() {
    let mine = pending(.queued)
    let theirs = pending(.queued, server: other)

    let snapshot = ImportActivitySnapshot(
      imports: [mine, theirs], serversNeedingSignIn: [server], now: now)

    #expect(snapshot[.needsAttention].map(\.id) == [mine.id])
    #expect(snapshot[.needsAttention][0].attention == .signIn)
    #expect(snapshot[.uploading].map(\.id) == [theirs.id])
  }

  @Test("An import carries its server task, and tasks from elsewhere are left out")
  func mergesTasks() {
    let uuid = UUID()
    let accepted = pending(.accepted, at: -ImportTaskReconciler.unconfirmedAfter) {
      $0.taskUuid = uuid
    }
    let tasks = [
      task(1, .STARTED, uuid: uuid), task(2, .PENDING), task(3, .SUCCESS),
      task(4, .FAILURE, duplicate: 9),
    ]

    let snapshot = ImportActivitySnapshot(imports: [accepted], tasks: [server: tasks], now: now)

    // Its task is still running, so it is not unconfirmed despite its age.
    #expect(snapshot[.processing].map(\.id) == [accepted.id])
    #expect(snapshot[.processing].first?.task?.id == 1)
    #expect(snapshot[.needsAttention].isEmpty)
    #expect(snapshot[.recent].isEmpty)
  }

  @Test("Drafts added together share a group")
  func draftGroups() {
    let batch = UUID()
    let alone = pending(.draft, at: -30)
    let first = pending(.draft, at: -20) { $0.batchId = batch }
    let between = pending(.draft, at: -10)
    let second = pending(.draft, at: -5) { $0.batchId = batch }

    let snapshot = ImportActivitySnapshot(
      imports: [alone, first, between, second], now: now)
    let groups = ImportDraftGroup.groups(of: snapshot[.drafts])

    #expect(groups.map(\.id) == [alone.id, batch, between.id])
    #expect(
      groups.map { $0.items.map(\.id) } == [[alone.id], [first.id, second.id], [between.id]])
  }

  @Test("The badge counts failures and unseen finished imports; servers count what they would lose")
  func counts() {
    let snapshot = ImportActivitySnapshot(
      imports: [
        pending(.failed), pending(.rejected), pending(.consumed),
        pending(.consumed) { $0.seenAt = now }, pending(.draft), pending(.queued),
        pending(.uploading), pending(.accepted), pending(.draft, server: other),
      ], now: now)

    #expect(snapshot.badgeCount == 3)
    // Draft, queued, uploading, failed and rejected; not what the server has.
    #expect(snapshot.unsentCounts == [server: 5, other: 1])
  }

  @Test("The model follows the rows, the engine's progress and the sign-in state")
  @MainActor
  func model() async throws {
    let harness = try EngineHarness()
    let model = ImportActivityModel(
      store: harness.store, engine: harness.engine, now: { harness.clock.now })
    model.start()

    let drafts = try await harness.imports.drafts("a.pdf", "b.pdf")
    try await waitUntil({ model.snapshot[.drafts].count == 2 }, "the drafts never appeared")
    #expect(model.unsentCount(serverID: harness.server) == 2)
    #expect(model.unsentCount(serverID: harness.imports.other) == 0)

    // A hanging upload shows its progress.
    harness.transport.script(.hang)
    try await harness.store.enqueue([drafts[0].id], of: harness.server)
    await harness.engine.kick()
    try await waitUntil(
      { model.snapshot[.uploading].first?.progress?.sentBytes == 1 },
      "the progress never appeared")
    await harness.engine.cancelUpload(drafts[0].id)
    await harness.engine.waitUntilIdle()
    try await waitUntil({ model.badgeCount == 1 }, "the failure never reached the badge")
    #expect(model.snapshot[.needsAttention].first?.attention == .failed)

    // A 401 parks the next one.
    harness.transport.script(.fail(.unauthorized(detail: "no"), sent: 0))
    try await harness.store.enqueue([drafts[1].id], of: harness.server)
    await harness.run()
    try await waitUntil(
      { model.snapshot[.needsAttention].contains { $0.attention == .signIn } },
      "the sign-in never appeared")

    // Finished imports count until seen.
    try harness.imports.database.setNeedsAuth(false, forConnection: harness.server)
    let task = UUID()
    harness.transport.script(.accept(task))
    await harness.run()
    try await harness.store.apply(.consume(documentID: 3, duplicateOf: nil), to: drafts[1].id)
    try await waitUntil({ model.badgeCount == 2 }, "the finished import never reached the badge")
    await model.markSeen()
    try await waitUntil({ model.badgeCount == 1 }, "seeing it never cleared the badge")

    model.setTasks(
      [self.task(7, .SUCCESS, uuid: task)], serverID: harness.server)
    #expect(model.snapshot[.recent].map(\.task?.id) == [7])
  }

  @Test("An accepted import becomes unconfirmed without a write")
  @MainActor
  func becomesUnconfirmed() async throws {
    let harness = try EngineHarness()
    let id = try await harness.queue("a.pdf")[0]
    await harness.run()
    harness.clock.advance(ImportTaskReconciler.unconfirmedAfter - 0.2)
    let model = ImportActivityModel(store: harness.store, now: { harness.clock.now })
    try await model.refresh()
    #expect(model.snapshot[.processing].map(\.id) == [id])

    harness.clock.advance(1)
    try await waitUntil(
      { model.snapshot[.needsAttention].first?.attention == .unconfirmed },
      "it never became unconfirmed")
  }

  @Test("A refresh picks up rows the observation did not deliver")
  @MainActor
  func refresh() async throws {
    let harness = try ImportHarness()
    let model = ImportActivityModel(store: harness.store)
    _ = try await harness.drafts("a.pdf")
    #expect(model.snapshot[.drafts].isEmpty)

    try await model.refresh()

    #expect(model.snapshot[.drafts].count == 1)
  }
}
