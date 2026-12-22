import CommonTestSupport
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

/// Uploads that go on without the process: how the engine hands them over,
/// picks them up again and reads their end.
@Suite("Import uploads outside the process")
struct ImportUploadTransferTests {
  private func waitUntilFollowed(_ id: UUID, _ transfers: StubImportTransfers) async throws {
    try await waitUntil({ await transfers.waiting.contains(id) }, "nobody follows the transfer")
  }

  @Test("An upload is handed over with its body, one at a time, and accepted with the answer")
  func handsOver() async throws {
    let harness = try EngineHarness(background: true)
    let transfers = try #require(harness.transfers)
    let ids = try await harness.queue("a.pdf", "b.pdf")
    let task = UUID()

    await harness.engine.kick()
    try await waitUntilFollowed(ids[0], transfers)
    #expect(await transfers.started == [ids[0]])
    #expect(await transfers.bodyExisted)
    #expect(harness.transport.uploads.isEmpty)

    await transfers.end(ids[0], .success(task))
    try await waitUntilFollowed(ids[1], transfers)
    #expect(try await harness.record(ids[0]).state == .accepted)
    #expect(try await harness.record(ids[0]).taskUuid == task)
    let body = harness.store.files.uploadBodyURL(for: ids[0])
    #expect(!FileManager.default.fileExists(atPath: body.path))

    await transfers.end(ids[1], .success(nil))
    await harness.engine.waitUntilIdle()
    #expect(try await harness.record(ids[1]).state == .accepted)
  }

  @Test("A server that does not answer leaves the import queued and hands nothing over")
  func unreachable() async throws {
    let harness = try EngineHarness(background: true)
    harness.transport.state.withLock { $0.requestError = StubImportTransport.offline }
    let id = try await harness.queue("a.pdf")[0]

    await harness.run()

    #expect(try await harness.record(id).state == .queued)
    #expect(try await harness.record(id).errorKind == .connectivity)
    #expect(await harness.transfers?.started == [])
    let body = harness.store.files.uploadBodyURL(for: id)
    #expect(!FileManager.default.fileExists(atPath: body.path))
  }

  @Test("When time runs out the upload goes on, and the next kick follows it again")
  func detaches() async throws {
    let harness = try EngineHarness(background: true)
    let transfers = try #require(harness.transfers)
    let id = try await harness.queue("a.pdf")[0]
    await harness.engine.kick()
    try await waitUntilFollowed(id, transfers)

    await harness.engine.cancelAll()
    await harness.engine.waitUntilIdle()
    #expect(try await harness.record(id).state == .uploading)
    #expect(await transfers.importIDs() == [id])

    // However long the app was away.
    harness.clock.advance(3600)
    await harness.engine.kick()
    try await waitUntilFollowed(id, transfers)
    await transfers.end(id, .success(nil))
    await harness.engine.waitUntilIdle()

    #expect(try await harness.record(id).state == .accepted)
    #expect(await transfers.started == [id])
    #expect(harness.transport.state.withLock { $0.lookups } == 0)
  }

  @Test("After a relaunch, a running upload is followed with its progress before the queue goes on")
  func adoptsRunning() async throws {
    let harness = try EngineHarness(background: true)
    let transfers = try #require(harness.transfers)
    let pending = try await harness.interrupted()
    let next = try await harness.queue("b.pdf")[0]
    await transfers.add(pending.id, sent: 40)

    await harness.engine.kick()
    try await waitUntilFollowed(pending.id, transfers)
    #expect(harness.engine.progress[pending.id]?.sentBytes == 40)
    #expect(await transfers.started == [])

    await transfers.end(pending.id, .success(nil))
    try await waitUntilFollowed(next, transfers)
    #expect(try await harness.record(pending.id).state == .accepted)
    await transfers.end(next, .success(nil))
    await harness.engine.waitUntilIdle()
  }

  @Test("An upload that ended while the app was gone is recorded")
  func adoptsEnded() async throws {
    let harness = try EngineHarness(background: true)
    let pending = try await harness.interrupted()
    await harness.transfers?.end(
      pending.id,
      .failure(RequestError.unexpectedStatusCode(code: .badRequest, detail: "Not supported")))

    await harness.run()

    let record = try await harness.record(pending.id)
    #expect(record.state == .failed)
    #expect(record.errorKind == .http)
    #expect(record.errorMessage == "Not supported")
  }

  @Test(
    "An upload the system stopped is sent again unless the server has it", arguments: [true, false])
  func stoppedBySystem(arrived: Bool) async throws {
    let harness = try EngineHarness(background: true)
    let transfers = try #require(harness.transfers)
    let pending = try await harness.interrupted(age: 5)
    if arrived {
      harness.transport.state.withLock { $0.documents[try! harness.checksum(of: pending)] = 9 }
    }
    await transfers.end(pending.id, .failure(ImportTransferInterrupted()))

    await harness.engine.kick()
    if !arrived {
      try await waitUntilFollowed(pending.id, transfers)
      await transfers.end(pending.id, .success(nil))
    }
    await harness.engine.waitUntilIdle()

    #expect(try await harness.record(pending.id).state == (arrived ? .consumed : .accepted))
    #expect(await transfers.started == (arrived ? [] : [pending.id]))
  }

  @Test("Discarding stops the upload and lets the next import go out")
  func discard() async throws {
    let harness = try EngineHarness(background: true)
    let transfers = try #require(harness.transfers)
    let ids = try await harness.queue("a.pdf", "b.pdf")
    await harness.engine.kick()
    try await waitUntilFollowed(ids[0], transfers)

    await harness.engine.cancelUpload(ids[0])
    try await harness.store.discard([ids[0]], in: [.uploading])

    try await waitUntilFollowed(ids[1], transfers)
    #expect(await transfers.importIDs() == [ids[1]])
    await transfers.end(ids[1], .success(nil))
    await harness.engine.waitUntilIdle()
  }

  @Test("A transfer whose import is gone is cancelled")
  func cancelsOrphans() async throws {
    let harness = try EngineHarness(background: true)
    let orphan = UUID()
    await harness.transfers?.add(orphan, sent: 10)

    await harness.run()

    #expect(await harness.transfers?.cancelled == [orphan])
  }
}
