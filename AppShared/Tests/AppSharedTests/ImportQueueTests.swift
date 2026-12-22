import CommonTestSupport
import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@Suite("Import queue")
struct ImportQueueTests {
  private struct Harness {
    let engine: EngineHarness
    let queue: ImportQueue

    var server: UUID { engine.server }

    init() throws {
      let engine = try EngineHarness()
      self.engine = engine
      let (server, transport, other, clock) = (
        engine.server, engine.transport, engine.otherTransport, engine.clock
      )
      queue = ImportQueue(
        store: engine.store, engine: engine.engine,
        reconciler: ImportTaskReconciler(
          store: engine.store, transport: { $0 == server ? transport : other },
          pollInterval: .milliseconds(5), now: { clock.now }))
    }

    func draft(_ name: String = "a.pdf") async throws -> UUID {
      try await engine.imports.drafts(name)[0].id
    }
  }

  @Test("Saving a draft uploads it")
  func save() async throws {
    let harness = try Harness()
    let id = try await harness.draft()

    try await harness.queue.save([id], of: harness.server)
    await harness.queue.waitForUploads()

    #expect(try await harness.engine.record(id).state == .accepted)
    #expect(harness.engine.transport.uploads.count == 1)
  }

  @Test("Retrying a failed import uploads it again")
  func retry() async throws {
    let harness = try Harness()
    harness.engine.transport.script(
      .fail(.unexpectedStatusCode(code: .badRequest, detail: nil), sent: 0))
    let id = try await harness.draft()
    try await harness.queue.save([id], of: harness.server)
    await harness.queue.waitForUploads()
    #expect(try await harness.engine.record(id).state == .failed)

    try await harness.queue.retry(id)
    await harness.queue.waitForUploads()

    #expect(try await harness.engine.record(id).state == .accepted)
    #expect(harness.engine.transport.uploads.count == 2)
  }

  @Test("Discarding an import that is uploading stops the upload and removes it")
  func discardWhileUploading() async throws {
    let harness = try Harness()
    harness.engine.transport.script(.hang)
    let id = try await harness.draft()
    try await harness.queue.save([id], of: harness.server)
    try await waitUntil { try await harness.engine.record(id).state == .uploading }

    try await harness.queue.discard([id], in: [.uploading])
    await harness.queue.waitForUploads()

    #expect(try await harness.engine.imports.database.pendingImport(id: id) == nil)
  }

  @Test("Discarding leaves an import the server has taken meanwhile")
  func discardAccepted() async throws {
    let harness = try Harness()
    let id = try await harness.draft()
    try await harness.queue.save([id], of: harness.server)
    await harness.queue.waitForUploads()

    try await harness.queue.discard([id], in: PendingImportRecord.State.unsent)

    #expect(try await harness.engine.record(id).state == .accepted)
    #expect(
      FileManager.default.fileExists(
        atPath: harness.engine.store.files.directory(for: id).path))
  }

  @Test("Resuming uploads what another process queued and follows what was accepted")
  func resume() async throws {
    let harness = try Harness()
    let task = UUID()
    harness.engine.transport.script(.accept(task))
    harness.engine.transport.state.withLock {
      $0.tasksByUUID[task] = PaperlessTask(
        id: 1, taskId: task, type: "file", status: .SUCCESS, acknowledged: false,
        relatedDocument: "12")
    }
    let id = try await harness.draft()
    try await harness.engine.store.enqueue([id], of: harness.server)

    await harness.queue.resume()
    await harness.queue.waitForUploads()
    // The engine's accepted event is not wired to the reconciler here.
    await harness.queue.reconciler.follow()
    await harness.queue.reconciler.waitUntilIdle()

    let record = try await harness.engine.record(id)
    #expect(record.state == .consumed)
    #expect(record.documentId == 12)
  }

  @Test("An accepted upload counts as its origin's feature")
  func uploadedFeature() {
    func record(_ origin: PendingImportRecord.Origin, source: String? = nil) -> PendingImportRecord
    {
      PendingImportRecord(serverId: UUID(), origin: origin, sourceApp: source)
    }
    #expect(record(.app).uploadedFeature == .importUploaded)
    #expect(record(.shareExtension, source: "Mail").uploadedFeature == .shareExtensionUploaded)
    #expect(record(.scanner).uploadedFeature == .scanUploaded)
    #expect(
      record(.scanner, source: PendingImportRecord.networkScannerSource).uploadedFeature
        == .networkScanUploaded)
  }
}
