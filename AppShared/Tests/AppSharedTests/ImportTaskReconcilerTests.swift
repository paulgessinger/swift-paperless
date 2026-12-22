import CommonTestSupport
import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@Suite("Import task reconciler")
struct ImportTaskReconcilerTests {
  private struct Harness {
    let engine: EngineHarness
    let reconciler: ImportTaskReconciler

    var transport: StubImportTransport { engine.transport }

    init() throws {
      let engine = try EngineHarness()
      self.engine = engine
      let (server, transport, other, clock) = (
        engine.server, engine.transport, engine.otherTransport, engine.clock
      )
      reconciler = ImportTaskReconciler(
        store: engine.store,
        transport: { $0 == server ? transport : other },
        pollInterval: .milliseconds(5),
        now: { clock.now })
    }

    /// An import uploaded and accepted under a fresh task id.
    func accepted(_ name: String = "a.pdf") async throws -> (id: UUID, task: UUID) {
      let task = UUID()
      transport.script(.accept(task))
      let id = try await engine.queue(name)[0]
      await engine.run()
      return (id, task)
    }

    func setTask(
      _ uuid: UUID, _ status: TaskStatus, result: String? = nil, created: UInt? = nil,
      related: String? = nil, duplicate: UInt? = nil
    ) {
      transport.state.withLock {
        $0.tasksByUUID[uuid] = PaperlessTask(
          id: 1, taskId: uuid, taskFileName: "a.pdf", type: "file", status: status,
          result: result, acknowledged: true, relatedDocument: related,
          duplicateDocumentId: duplicate, createdDocumentId: created)
      }
    }
  }

  @Test("A finished task consumes the import with the document id and frees its files")
  func success() async throws {
    let harness = try Harness()
    let (id, task) = try await harness.accepted()
    let directory = harness.engine.store.files.directory(for: id)
    #expect(FileManager.default.fileExists(atPath: directory.path))

    // Still running: nothing changes, and the import is still waited for.
    harness.setTask(task, .STARTED)
    #expect(await harness.reconciler.reconcile())
    #expect(try await harness.engine.record(id).state == .accepted)

    harness.setTask(task, .SUCCESS, created: 91)
    #expect(await harness.reconciler.reconcile() == false)

    let record = try await harness.engine.record(id)
    #expect(record.state == .consumed)
    #expect(record.documentId == 91)
    #expect(record.duplicateOf == nil)
    #expect(record.finishedAt == harness.engine.clock.now)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    // What was sent still reads from the rows.
    let files = try #require(try await harness.engine.imports.database.pendingImport(id: id)).files
    #expect(files.map(\.originalFilename) == ["a.pdf"])
  }

  @Test("An older server names the created document as text")
  func successWithRelatedDocument() async throws {
    let harness = try Harness()
    let (id, task) = try await harness.accepted()
    harness.setTask(task, .SUCCESS, related: "17")

    await harness.reconciler.reconcile()

    #expect(try await harness.engine.record(id).documentId == 17)
  }

  @Test("A duplicate the server kept with a warning is consumed, naming the other document")
  func consumedDuplicate() async throws {
    let harness = try Harness()
    let (id, task) = try await harness.accepted()
    harness.setTask(task, .SUCCESS, created: 92, duplicate: 40)

    await harness.reconciler.reconcile()

    let record = try await harness.engine.record(id)
    #expect(record.state == .consumed)
    #expect(record.documentId == 92)
    #expect(record.duplicateOf == 40)
  }

  @Test("A duplicate the server refused is rejected with the existing document, not failed")
  func rejectedDuplicate() async throws {
    let harness = try Harness()
    let (id, task) = try await harness.accepted()
    harness.setTask(
      task, .FAILURE, result: "a.pdf: Not consuming a.pdf: It is a duplicate of Invoice (#40)",
      duplicate: 40)

    await harness.reconciler.reconcile()

    let record = try await harness.engine.record(id)
    #expect(record.state == .rejected)
    #expect(record.errorKind == .duplicate)
    #expect(record.duplicateOf == 40)
    #expect(record.documentId == nil)
    // The files stay: the user may still apply them to the existing document.
    #expect(
      FileManager.default.fileExists(atPath: harness.engine.store.files.directory(for: id).path))
  }

  @Test("A failed task rejects the import with the server's message, and a retry uploads again")
  func failure() async throws {
    let harness = try Harness()
    let (id, task) = try await harness.accepted()
    harness.setTask(task, .FAILURE, result: "Unsupported mime type application/zip")

    await harness.reconciler.reconcile()

    let record = try await harness.engine.record(id)
    #expect(record.state == .rejected)
    #expect(record.errorKind == .processing)
    #expect(record.errorMessage == "Unsupported mime type application/zip")
    #expect(record.serverReached == true)
    #expect(record.duplicateOf == nil)

    try await harness.engine.store.retry(id)
    await harness.engine.run()
    #expect(try await harness.engine.record(id).state == .accepted)
    #expect(harness.transport.uploads.count == 2)
  }

  @Test("A task the server does not know leaves the import accepted, then unconfirmed")
  func unconfirmed() async throws {
    let harness = try Harness()
    let (id, _) = try await harness.accepted()

    #expect(await harness.reconciler.reconcile())
    var record = try await harness.engine.record(id)
    #expect(record.state == .accepted)
    #expect(!ImportTaskReconciler.isUnconfirmed(record, now: harness.engine.clock.now))

    harness.engine.clock.advance(ImportTaskReconciler.unconfirmedAfter)
    // No longer waited for, and never uploaded again.
    #expect(await harness.reconciler.reconcile() == false)
    record = try await harness.engine.record(id)
    #expect(record.state == .accepted)
    #expect(ImportTaskReconciler.isUnconfirmed(record, now: harness.engine.clock.now))
    await harness.engine.run()
    #expect(harness.transport.uploads.count == 1)
  }

  @Test("A server that cannot be asked leaves its imports as they are")
  func unreachable() async throws {
    let harness = try Harness()
    let (id, task) = try await harness.accepted()
    harness.setTask(task, .SUCCESS, created: 5)
    harness.transport.state.withLock { $0.lookupError = StubImportTransport.offline }

    #expect(await harness.reconciler.reconcile() == false)
    #expect(try await harness.engine.record(id).state == .accepted)
  }

  /// An import whose answer was lost and which adopted a running task.
  private func adopted(_ harness: Harness) async throws -> (pending: PendingImport, task: UUID) {
    let task = UUID()
    let pending = try await harness.engine.interrupted()
    harness.transport.state.withLock {
      $0.tasks = [
        PaperlessTask(
          id: 1, taskId: task, taskFileName: "a.pdf", dateCreated: pending.record.uploadStartedAt,
          type: "file", status: .STARTED, acknowledged: false)
      ]
    }
    await harness.engine.run()
    harness.transport.state.withLock { $0.tasks = [] }
    #expect(try await harness.engine.record(pending.id).taskUuid == task)
    return (pending, task)
  }

  @Test("An adopted task consumes the import only if the document has its checksum")
  func adoptedTask() async throws {
    let harness = try Harness()
    let (pending, task) = try await adopted(harness)
    harness.setTask(task, .SUCCESS, created: 50)
    let checksum = try harness.engine.checksum(of: pending)
    harness.transport.state.withLock { $0.documents[checksum] = 50 }

    await harness.reconciler.reconcile()

    let record = try await harness.engine.record(pending.id)
    #expect(record.state == .consumed)
    #expect(record.documentId == 50)
  }

  @Test("An adopted task of another upload sends the import again and keeps its files")
  func adoptedForeignTask() async throws {
    let harness = try Harness()
    let (pending, task) = try await adopted(harness)
    harness.setTask(task, .SUCCESS, created: 50)

    await harness.reconciler.reconcile()

    let record = try await harness.engine.record(pending.id)
    #expect(record.state == .queued)
    #expect(record.taskUuid == nil)
    #expect(
      FileManager.default.fileExists(
        atPath: harness.engine.store.files.url(for: pending.files[0]).path))
    await harness.engine.run()
    #expect(harness.transport.uploads.count == 1)
    #expect(try await harness.engine.record(pending.id).state == .accepted)
  }

  @Test("Following polls until the task has ended")
  func follow() async throws {
    let harness = try Harness()
    let (id, task) = try await harness.accepted()
    harness.setTask(task, .PENDING)

    await harness.reconciler.follow()
    try await waitUntil(
      { harness.transport.state.withLock { $0.lookups } >= 3 }, "the task was not polled")
    #expect(try await harness.engine.record(id).state == .accepted)

    harness.setTask(task, .SUCCESS, created: 8)
    await harness.reconciler.waitUntilIdle()
    #expect(try await harness.engine.record(id).state == .consumed)
  }

  @Test("Consumed imports are pruned once their history is old enough")
  func pruneHistory() async throws {
    let harness = try Harness()
    let (old, oldTask) = try await harness.accepted("old.pdf")
    harness.setTask(oldTask, .SUCCESS, created: 1)
    await harness.reconciler.reconcile()
    harness.engine.clock.advance(ImportStore.historyRetention + 1)
    let (recent, recentTask) = try await harness.accepted("recent.pdf")
    harness.setTask(recentTask, .SUCCESS, created: 2)
    await harness.reconciler.reconcile()

    #expect(try await harness.engine.store.pruneHistory() == [old])
    #expect(try await harness.engine.imports.database.pendingImports().map(\.id) == [recent])
  }
}
