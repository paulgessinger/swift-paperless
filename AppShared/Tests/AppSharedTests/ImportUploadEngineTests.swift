import CommonTestSupport
import CoreGraphics
import DataModel
import Foundation
import Networking
import Persistence
import Testing
import os

@testable import AppShared

/// An engine over an ``ImportHarness`` and a stub transport per server.
struct EngineHarness {
  let imports: ImportHarness
  let clock = TestClock()
  let transport = StubImportTransport()
  let otherTransport = StubImportTransport()
  let online = OSAllocatedUnfairLock(initialState: true)
  let transfers: StubImportTransfers?
  let engine: ImportUploadEngine

  var store: ImportStore { imports.store }
  var server: UUID { imports.server }

  /// - Parameter background: whether uploads go through ``transfers``.
  init(
    background: Bool = false, taskCheckInterval: TimeInterval = 600,
    lookupRetryInterval: TimeInterval = 600
  ) throws {
    let clock = clock
    transfers = background ? StubImportTransfers() : nil
    transport.state.withLock { $0.makesRequests = background }
    imports = try ImportHarness(now: { clock.now })
    engine = Self.makeEngine(
      imports: imports, clock: clock, online: online, transport: transport,
      otherTransport: otherTransport, transfers: transfers,
      taskCheckInterval: taskCheckInterval, lookupRetryInterval: lookupRetryInterval)
  }

  /// Another engine over the same rows, as a second process would run one.
  func secondEngine(ownsQueue: Bool = true) -> ImportUploadEngine {
    Self.makeEngine(
      imports: imports, clock: clock, online: online, transport: transport,
      otherTransport: otherTransport, transfers: transfers,
      ownsQueue: ownsQueue)
  }

  private static func makeEngine(
    imports: ImportHarness, clock: TestClock, online: OSAllocatedUnfairLock<Bool>,
    transport: StubImportTransport, otherTransport: StubImportTransport,
    transfers: StubImportTransfers?, ownsQueue: Bool = true,
    taskCheckInterval: TimeInterval = 600, lookupRetryInterval: TimeInterval = 600
  ) -> ImportUploadEngine {
    let server = imports.server
    return ImportUploadEngine(
      store: imports.store,
      transport: { $0 == server ? transport : otherTransport },
      transfers: transfers, ownsQueue: ownsQueue,
      isOnline: { online.withLock { $0 } },
      taskCheckInterval: taskCheckInterval,
      lookupRetryInterval: lookupRetryInterval,
      now: { clock.now })
  }

  /// Queued single-file imports, saved a second apart in the given order.
  func queue(_ names: String..., on serverID: UUID? = nil) async throws -> [UUID] {
    var ids: [UUID] = []
    for name in names {
      let draft = try await imports.store.createDrafts(
        documents: [[try imports.source(name, bytes: 100)]], serverID: serverID ?? server,
        origin: .app)[0]
      try await store.enqueue([draft.id], of: serverID ?? server)
      clock.advance(1)
      ids.append(draft.id)
    }
    return ids
  }

  func run() async {
    await engine.kick()
    await engine.waitUntilIdle()
  }

  func record(_ id: UUID) async throws -> PendingImportRecord {
    try #require(try await imports.database.pendingImport(id: id)).record
  }

  /// An import a process claimed and then died on, `age` seconds ago.
  func interrupted(_ name: String = "a.pdf", age: TimeInterval = 600) async throws -> PendingImport
  {
    let id = try await queue(name)[0]
    try await store.apply(.beginUpload(filename: name), to: id)
    clock.advance(age)
    return try #require(try await imports.database.pendingImport(id: id))
  }

  func checksum(of pending: PendingImport) throws -> String {
    try ImportChecksum.candidates(of: store.files.url(for: pending.files[0]))[0]
  }
}

@Suite("Import upload engine")
struct ImportUploadEngineTests {
  @Test("Queued imports go out one at a time per server, in the order saved")
  func uploadsInOrder() async throws {
    let harness = try EngineHarness()
    let task = UUID()
    harness.transport.script(.accept(task))
    let ids = try await harness.queue("a.pdf", "b.pdf", "c.pdf")
    let foreign = try await harness.queue("x.pdf", on: harness.imports.other)

    await harness.run()

    #expect(harness.transport.uploads.map(\.filename) == ["a.pdf", "b.pdf", "c.pdf"])
    #expect(harness.transport.state.withLock { $0.maxRunning } == 1)
    #expect(harness.otherTransport.uploads.map(\.filename) == ["x.pdf"])
    for id in ids + foreign {
      #expect(try await harness.record(id).state == .accepted)
    }
    let first = try await harness.record(ids[0])
    #expect(first.taskUuid == task)
    #expect(first.attemptCount == 1)
    #expect(first.uploadFilename == "a.pdf")
    #expect(first.errorKind == nil)
  }

  @Test("Byte progress and state changes are announced; progress ends with the upload")
  func progress() async throws {
    let harness = try EngineHarness()
    let id = try await harness.queue("a.pdf")[0]
    let events = OSAllocatedUnfairLock<[ImportUploadEngine.Event]>(initialState: [])
    let stream = harness.engine.events.subscribe()
    let collector = Task {
      for await event in stream {
        events.withLock { $0.append(event) }
      }
    }

    await harness.run()
    try await waitUntil({ events.withLock { $0.count } >= 4 }, "the events never arrived")
    collector.cancel()

    func progress(_ sent: Int64) -> ImportUploadEngine.Event {
      .progress(.init(importID: id, serverID: harness.server, sentBytes: sent, totalBytes: 100))
    }
    #expect(
      events.withLock { $0 } == [
        .changed(importID: id, state: .uploading), progress(50), progress(100),
        .changed(importID: id, state: .accepted),
      ])
    #expect(harness.engine.progress.isEmpty)
  }

  @Test("Offline, nothing is attempted and the import stays queued")
  func staysQueuedOffline() async throws {
    let harness = try EngineHarness()
    let id = try await harness.queue("a.pdf")[0]
    harness.online.withLock { $0 = false }

    await harness.run()
    #expect(harness.transport.uploads.isEmpty)
    #expect(try await harness.record(id).state == .queued)

    harness.online.withLock { $0 = true }
    await harness.run()
    #expect(try await harness.record(id).state == .accepted)
  }

  @Test("An attempt that does not reach the server is queued again and holds the line")
  func unreachableIsPostponed() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.fail(StubImportTransport.offline, sent: 0))
    let ids = try await harness.queue("a.pdf", "b.pdf")

    await harness.run()

    let first = try await harness.record(ids[0])
    #expect(first.state == .queued)
    #expect(first.errorKind == .connectivity)
    #expect(first.attemptCount == 1)
    // The second waits behind it instead of overtaking.
    #expect(harness.transport.uploads.map(\.filename) == ["a.pdf"])
    #expect(try await harness.record(ids[1]).state == .queued)

    await harness.run()
    #expect(harness.transport.uploads.map(\.filename) == ["a.pdf", "a.pdf", "b.pdf"])
    #expect(try await harness.record(ids[0]).state == .accepted)
    #expect(try await harness.record(ids[0]).errorKind == nil)
  }

  @Test("A 401 parks the server's imports for a sign-in without failing them")
  func unauthorizedParks() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.fail(.unauthorized(detail: "Invalid token"), sent: 0))
    let ids = try await harness.queue("a.pdf", "b.pdf")

    await harness.run()

    let first = try await harness.record(ids[0])
    #expect(first.state == .queued)
    #expect(first.errorKind == .unauthorized)
    #expect(first.errorStatus == 401)
    #expect(try harness.imports.database.connection(id: harness.server)?.needsAuth == true)

    // Nothing goes out while the server waits for the sign-in.
    await harness.run()
    #expect(harness.transport.uploads.count == 1)
    #expect(try await harness.record(ids[1]).state == .queued)

    try harness.imports.database.setNeedsAuth(false, forConnection: harness.server)
    await harness.run()
    #expect(try await harness.record(ids[0]).state == .accepted)
    #expect(try await harness.record(ids[1]).state == .accepted)
  }

  @Test("A server error fails the import, is not retried, and lets the next one through")
  func serverErrorFails() async throws {
    let harness = try EngineHarness()
    harness.transport.script(
      .fail(.unexpectedStatusCode(code: .badRequest, detail: "File type not supported"), sent: 100))
    let ids = try await harness.queue("a.docx", "b.pdf")

    await harness.run()
    await harness.run()

    let failed = try await harness.record(ids[0])
    #expect(failed.state == .failed)
    #expect(failed.errorKind == .http)
    #expect(failed.errorStatus == 400)
    #expect(failed.errorMessage == "File type not supported")
    #expect(harness.transport.uploads.map(\.filename) == ["a.docx", "b.pdf"])
    #expect(try await harness.record(ids[1]).state == .accepted)

    // The user's retry sends it again, without asking the server first: the
    // answer of the failed attempt was known.
    try await harness.store.retry(ids[0])
    await harness.run()
    #expect(try await harness.record(ids[0]).state == .accepted)
    #expect(harness.transport.state.withLock { $0.lookups } == 0)
  }

  @Test("An import whose file is gone fails before the server is contacted")
  func preparationFails() async throws {
    let harness = try EngineHarness()
    let id = try await harness.queue("a.pdf")[0]
    let pending = try #require(try await harness.imports.database.pendingImport(id: id))
    try FileManager.default.removeItem(at: harness.store.files.url(for: pending.files[0]))

    await harness.run()

    let record = try await harness.record(id)
    #expect(record.state == .failed)
    #expect(record.errorKind == .preparation)
    #expect(harness.transport.uploads.isEmpty)
  }

  @Test("A lost answer fails with an unknown outcome and is never resent on its own")
  func lostAnswer() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.fail(StubImportTransport.lost, sent: 100))
    let id = try await harness.queue("a.pdf")[0]

    await harness.run()
    await harness.run()

    let record = try await harness.record(id)
    #expect(record.state == .failed)
    #expect(record.errorKind == .unknownOutcome)
    #expect(harness.transport.uploads.count == 1)
  }

  @Test("Retrying an unknown outcome finds the document that did arrive")
  func retryFindsDocument() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.fail(StubImportTransport.lost, sent: 100))
    let id = try await harness.queue("a.pdf")[0]
    await harness.run()
    let pending = try #require(try await harness.imports.database.pendingImport(id: id))
    harness.transport.state.withLock { $0.documents[try! harness.checksum(of: pending)] = 77 }

    try await harness.store.retry(id)
    await harness.run()

    let record = try await harness.record(id)
    #expect(record.state == .consumed)
    #expect(record.documentId == 77)
    #expect(harness.transport.uploads.count == 1)
  }

  /// The server is running a task that may be the interrupted upload of
  /// `pending`.
  private func runTask(for pending: PendingImport, _ harness: EngineHarness) {
    harness.transport.state.withLock {
      $0.tasks = [
        // Same name, but from long before this upload.
        PaperlessTask(
          id: 1, taskId: UUID(), taskFileName: "a.pdf",
          dateCreated: pending.record.uploadStartedAt?.addingTimeInterval(-86_400), type: "file",
          status: .STARTED, acknowledged: false),
        PaperlessTask(
          id: 2, taskId: UUID(), taskFileName: "a.pdf",
          dateCreated: pending.record.uploadStartedAt, type: "file", status: .STARTED,
          acknowledged: false),
      ]
    }
  }

  @Test(
    "While a task may be a lost upload's, the import waits and others go out; then its checksum tells",
    arguments: [true, false])
  func waitsForTask(arrived: Bool) async throws {
    let harness = try EngineHarness()
    let pending = try await harness.interrupted(age: 60)
    let next = try await harness.queue("b.pdf")[0]
    runTask(for: pending, harness)

    await harness.run()

    #expect(try await harness.record(pending.id).state == .queued)
    #expect(try await harness.record(pending.id).errorKind == .unknownOutcome)
    #expect(try await harness.record(next).state == .accepted)
    #expect(harness.transport.uploads.map(\.filename) == ["b.pdf"])

    harness.transport.state.withLock {
      $0.tasks = []
      if arrived { $0.documents[try! harness.checksum(of: pending)] = 9 }
    }
    await harness.run()

    #expect(try await harness.record(pending.id).state == (arrived ? .consumed : .accepted))
    #expect(harness.transport.uploads.count == (arrived ? 1 : 2))
  }

  @Test("The engine asks again by itself whether the task has ended")
  func asksAgain() async throws {
    let harness = try EngineHarness(taskCheckInterval: 0.02)
    let pending = try await harness.interrupted(age: 60)
    runTask(for: pending, harness)
    await harness.run()
    #expect(try await harness.record(pending.id).state == .queued)

    harness.transport.state.withLock { $0.tasks = [] }

    try await waitUntil(
      { try await harness.record(pending.id).state == .accepted }, "the import was not sent")
  }

  @Test(
    "An import that waited long enough for running tasks is left to the user, however new they are")
  func taskNeverEnds() async throws {
    let harness = try EngineHarness()
    let pending = try await harness.interrupted()
    runTask(for: pending, harness)
    await harness.run()
    #expect(try await harness.record(pending.id).state == .queued)

    harness.clock.advance(ImportUploadEngine.taskPatience)
    harness.transport.state.withLock {
      $0.tasks = [
        PaperlessTask(
          id: 3, taskId: UUID(), taskFileName: "a.pdf", dateCreated: harness.clock.now,
          type: "file", status: .STARTED, acknowledged: false)
      ]
    }
    await harness.run()

    #expect(try await harness.record(pending.id).state == .failed)
    #expect(try await harness.record(pending.id).errorKind == .unknownOutcome)
    #expect(harness.transport.uploads.isEmpty)
  }

  @Test("A heartbeat from before the clock was set back does not hold up the queue")
  func clockSetBack() async throws {
    let harness = try EngineHarness()
    let pending = try await harness.interrupted(age: -3600)
    let next = try await harness.queue("b.pdf")[0]

    let other = harness.secondEngine(ownsQueue: false)
    await other.kick(for: [next])
    await other.waitUntilIdle()
    #expect(try await harness.record(next).state == .accepted)

    await harness.run()
    #expect(try await harness.record(pending.id).state == .accepted)
  }

  @Test("A task that ended, or that another import has, is not taken for a lost upload's")
  func ignoresOtherTasks() async throws {
    let harness = try EngineHarness()
    let taken = UUID()
    harness.transport.script(.accept(taken), .fail(StubImportTransport.lost, sent: 100))
    let ids = try await harness.queue("a.pdf", "a.pdf")
    await harness.run()
    let started = try #require(try await harness.record(ids[1]).uploadStartedAt)
    harness.transport.state.withLock {
      $0.tasks = [
        PaperlessTask(
          id: 1, taskId: taken, taskFileName: "a.pdf", dateCreated: started, type: "file",
          status: .STARTED, acknowledged: false),
        PaperlessTask(
          id: 2, taskId: UUID(), taskFileName: "a.pdf", dateCreated: started, type: "file",
          status: .SUCCESS, acknowledged: false, relatedDocument: "9"),
      ]
    }

    try await harness.store.retry(ids[1])
    await harness.run()

    #expect(try await harness.record(ids[1]).state == .accepted)
    #expect(try await harness.record(ids[1]).taskUuid != taken)
    #expect(harness.transport.uploads.count == 3)
  }

  @Test("An unknown outcome survives a retry that fails before the server was asked")
  func unknownOutcomeSurvives() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.fail(StubImportTransport.lost, sent: 100))
    let id = try await harness.queue("a.pdf")[0]
    await harness.run()
    let pending = try #require(try await harness.imports.database.pendingImport(id: id))
    let file = harness.store.files.url(for: pending.files[0])
    let hidden = file.appendingPathExtension("hidden")
    try FileManager.default.moveItem(at: file, to: hidden)
    try await harness.store.retry(id)
    await harness.run()
    #expect(try await harness.record(id).state == .failed)
    #expect(try await harness.record(id).errorKind == .unknownOutcome)

    try FileManager.default.moveItem(at: hidden, to: file)
    harness.transport.state.withLock { $0.documents[try! harness.checksum(of: pending)] = 77 }
    try await harness.store.retry(id)
    await harness.run()

    #expect(try await harness.record(id).documentId == 77)
    #expect(harness.transport.uploads.count == 1)
  }

  @Test("Retrying an unknown outcome uploads again only when the server has nothing")
  func retryUploadsWhenNothingArrived() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.fail(StubImportTransport.lost, sent: 100))
    let id = try await harness.queue("a.pdf")[0]
    await harness.run()

    // The server cannot be asked: the import keeps its unknown outcome.
    harness.transport.state.withLock { $0.lookupError = StubImportTransport.offline }
    try await harness.store.retry(id)
    await harness.run()
    #expect(try await harness.record(id).state == .queued)
    #expect(try await harness.record(id).errorKind == .unknownOutcome)
    #expect(harness.transport.uploads.count == 1)

    harness.transport.state.withLock { $0.lookupError = nil }
    await harness.run()
    #expect(try await harness.record(id).state == .accepted)
    #expect(harness.transport.uploads.count == 2)
  }

  @Test("After a relaunch, an interrupted upload that arrived is consumed")
  func recoveryFindsDocument() async throws {
    let harness = try EngineHarness()
    let pending = try await harness.interrupted()
    harness.transport.state.withLock { $0.documents[try! harness.checksum(of: pending)] = 12 }

    await harness.run()

    let record = try await harness.record(pending.id)
    #expect(record.state == .consumed)
    #expect(record.documentId == 12)
    #expect(harness.transport.uploads.isEmpty)
  }

  @Test("After a relaunch, an interrupted upload the server does not have is sent again")
  func recoveryResends() async throws {
    let harness = try EngineHarness()
    let pending = try await harness.interrupted()

    await harness.run()

    #expect(try await harness.record(pending.id).state == .accepted)
    #expect(harness.transport.uploads.map(\.filename) == ["a.pdf"])
    #expect(harness.transport.state.withLock { $0.lookups } > 0)
  }

  @Test("The Share Extension leaves interrupted uploads to the app")
  func extensionDoesNotRecover() async throws {
    let harness = try EngineHarness()
    let pending = try await harness.interrupted()
    let engine = harness.secondEngine(ownsQueue: false)

    await engine.kick()
    await engine.waitUntilIdle()

    #expect(try await harness.record(pending.id).state == .uploading)
    #expect(harness.transport.state.withLock { $0.lookups } == 0)
  }

  @Test("An upload another process is still sending is left alone")
  func recoverySkipsLiveUploads() async throws {
    let harness = try EngineHarness()
    let pending = try await harness.interrupted(age: 10)

    await harness.run()

    #expect(try await harness.record(pending.id).state == .uploading)
    #expect(harness.transport.state.withLock { $0.lookups } == 0)
  }

  @Test("An interrupted upload is not sent again while the server cannot be asked")
  func recoveryWaitsForServer() async throws {
    let harness = try EngineHarness()
    let pending = try await harness.interrupted()
    harness.transport.state.withLock { $0.lookupError = StubImportTransport.offline }

    await harness.run()
    #expect(try await harness.record(pending.id).state == .queued)
    #expect(try await harness.record(pending.id).errorKind == .unknownOutcome)
    #expect(harness.transport.uploads.isEmpty)

    harness.transport.state.withLock { $0.lookupError = nil }
    await harness.run()
    #expect(try await harness.record(pending.id).state == .accepted)
  }

  @Test("The engine asks again by itself once the server may be reached again")
  func asksUnreachableServerAgain() async throws {
    let harness = try EngineHarness(lookupRetryInterval: 0.02)
    let pending = try await harness.interrupted()
    harness.transport.state.withLock { $0.lookupError = StubImportTransport.offline }
    await harness.run()
    #expect(try await harness.record(pending.id).state == .queued)

    harness.transport.state.withLock { $0.lookupError = nil }

    try await waitUntil(
      { try await harness.record(pending.id).state == .accepted }, "the import was not sent")
  }

  @Test("What became of an attempt does not touch the next one")
  func lateOutcome() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.hang, .hang)
    let id = try await harness.queue("a.pdf")[0]
    let suspended = harness.secondEngine(ownsQueue: false)
    await suspended.kick(for: [id])
    try await waitUntil({ suspended.progress[id] != nil }, "the first upload never started")

    harness.clock.advance(60)
    await harness.engine.kick()
    try await waitUntil({ harness.engine.progress[id] != nil }, "the second upload never started")
    await suspended.cancelUpload(id)
    await suspended.waitUntilIdle()

    let record = try await harness.record(id)
    #expect(record.state == .uploading)
    #expect(record.attemptCount == 2)

    await harness.engine.cancelUpload(id)
    await harness.engine.waitUntilIdle()
    #expect(try await harness.record(id).state == .failed)
  }

  @Test("Several images go up as one PDF named after the title")
  func combinedImages() async throws {
    let harness = try EngineHarness()
    let fixtures = harness.imports.fixtures
    let draft = try await harness.store.createDrafts(
      documents: [
        [
          ImportSource(url: try ImportFixtures.image("p1.jpg", type: .jpeg, in: fixtures)),
          ImportSource(url: try ImportFixtures.image("p2.png", type: .png, in: fixtures)),
        ]
      ], serverID: harness.server, origin: .app)[0]
    try await harness.store.updateMetadata(id: draft.id, of: harness.server) {
      $0.title = "Lease 2026"
    }
    try await harness.store.enqueue([draft.id], of: harness.server)

    await harness.run()

    #expect(harness.transport.uploads.map(\.filename) == ["Lease 2026.pdf"])
    let payload = harness.store.files.payloadURL(for: draft.id)
    #expect(CGPDFDocument(payload as CFURL)?.numberOfPages == 2)
    #expect(try await harness.record(draft.id).state == .accepted)
  }

  @Test("Several files that are not all images cannot be combined")
  func mixedFilesFail() async throws {
    let harness = try EngineHarness()
    let draft = try await harness.store.createDrafts(
      documents: [[try harness.imports.source("a.pdf"), try harness.imports.source("b.txt")]],
      serverID: harness.server, origin: .app)[0]
    try await harness.store.enqueue([draft.id], of: harness.server)

    await harness.run()

    #expect(try await harness.record(draft.id).errorKind == .preparation)
    #expect(harness.transport.uploads.isEmpty)
  }

  @Test("Two engines on the same rows upload every import once")
  func twoEngines() async throws {
    let harness = try EngineHarness()
    let second = harness.secondEngine()
    let ids = try await harness.queue("a.pdf", "b.pdf", "c.pdf", "d.pdf")

    await harness.engine.kick()
    await second.kick()
    await harness.engine.waitUntilIdle()
    await second.waitUntilIdle()

    #expect(
      harness.transport.uploads.map(\.filename).sorted() == ["a.pdf", "b.pdf", "c.pdf", "d.pdf"])
    #expect(harness.transport.state.withLock { $0.maxRunning } == 1)
    for id in ids {
      #expect(try await harness.record(id).state == .accepted)
    }
  }

  @Test("Nothing goes out while another process sends an import of the same server")
  func waitsForOtherProcess() async throws {
    let harness = try EngineHarness()
    let sending = try await harness.interrupted("a.pdf", age: 10)
    let id = try await harness.queue("b.pdf")[0]
    let foreign = try await harness.queue("x.pdf", on: harness.imports.other)[0]

    await harness.run()
    #expect(harness.transport.uploads.isEmpty)
    #expect(try await harness.record(id).state == .queued)
    #expect(try await harness.record(id).attemptCount == 0)
    #expect(try await harness.record(foreign).state == .accepted)

    try await harness.store.apply(.accept(taskUUID: nil), to: sending.id)
    await harness.run()
    #expect(try await harness.record(id).state == .accepted)
  }

  @Test("Without the queue, an engine uploads only the imports it was given")
  func uploadsOnlyGiven() async throws {
    let harness = try EngineHarness()
    let others =
      try await harness.queue("a.pdf")
      + harness.queue(
        "x.pdf", on: harness.imports.other)
    let mine = try await harness.queue("b.pdf")
    let engine = harness.secondEngine(ownsQueue: false)

    await engine.kick()
    await engine.kick(for: mine)
    await engine.waitUntilIdle()

    #expect(harness.transport.uploads.map(\.filename) == ["b.pdf"])
    #expect(harness.otherTransport.uploads.isEmpty)
    #expect(try await harness.record(mine[0]).state == .accepted)
    for id in others {
      #expect(try await harness.record(id).state == .queued)
    }
  }

  @Test("What one engine could not send, another sends later")
  func handOff() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.fail(StubImportTransport.offline, sent: 0))
    let id = try await harness.queue("a.pdf")[0]
    await harness.run()
    #expect(try await harness.record(id).state == .queued)

    let app = harness.secondEngine()
    await app.kick()
    await app.waitUntilIdle()

    #expect(try await harness.record(id).state == .accepted)
  }

  @Test("Discarding an import stops its upload")
  func discardWhileUploading() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.hang)
    let ids = try await harness.queue("a.pdf", "b.pdf")

    await harness.engine.kick()
    try await waitUntil({ harness.engine.progress[ids[0]] != nil }, "the upload never started")
    try await harness.store.discard([ids[0]], in: [.uploading])
    await harness.engine.cancelUpload(ids[0])
    await harness.engine.waitUntilIdle()

    #expect(try await harness.imports.database.pendingImport(id: ids[0]) == nil)
    #expect(try await harness.record(ids[1]).state == .accepted)
  }

  @Test("An upload cut off when time runs out has an unknown outcome and ends the worker")
  func cancelAll() async throws {
    let harness = try EngineHarness()
    harness.transport.script(.hang)
    let ids = try await harness.queue("a.pdf", "b.pdf")

    await harness.engine.kick()
    try await waitUntil({ harness.engine.progress[ids[0]] != nil }, "the upload never started")
    await harness.engine.cancelAll()
    await harness.engine.waitUntilIdle()

    // Bytes had been sent, so the document may exist.
    #expect(try await harness.record(ids[0]).state == .failed)
    #expect(try await harness.record(ids[0]).errorKind == .unknownOutcome)
    #expect(try await harness.record(ids[1]).state == .queued)

    await harness.run()
    #expect(try await harness.record(ids[1]).state == .accepted)
  }
}

@Suite("Import upload outcome")
struct ImportUploadOutcomeTests {
  private func classify(_ error: any Error, sent: Int64 = 0) -> ImportUploadOutcome {
    ImportUploadOutcome.classify(error, bytesSent: sent)
  }

  @Test("Only a connectivity failure without a byte sent counts as not reached")
  func connectivity() {
    #expect(
      classify(StubImportTransport.offline)
        == .postpone(.connectivity(message: "offline")))
    #expect(
      classify(StubImportTransport.lost, sent: 10)
        == .fail(.unknownOutcome(message: "lost")))
  }

  @Test("A 401 is postponed; other statuses fail with their code")
  func statuses() {
    #expect(
      classify(RequestError.unauthorized(detail: "no"))
        == .postpone(
          .unauthorized(message: "no")))
    #expect(
      classify(RequestError.forbidden(detail: "no"))
        == .fail(.http(.forbidden, message: "no")))
    #expect(
      classify(RequestError.unexpectedStatusCode(code: .internalServerError, detail: nil))
        == .fail(.http(.internalServerError)))
    #expect(
      classify(DocumentCreateError.tooLarge)
        == .fail(.http(.contentTooLarge)))
  }

  @Test("A failure a retry cannot fix waits for the user even though nothing was sent")
  func waitsForUser() {
    #expect(
      classify(RequestError.certificate(detail: "untrusted"))
        == .fail(.connectivity(message: "untrusted")))
    #expect(
      classify(RequestError.localNetworkDenied)
        == .fail(.connectivity()))
  }

  @Test("A cancelled upload is postponed if nothing was sent, unknown otherwise")
  func cancellation() {
    #expect(
      classify(CancellationError())
        == .postpone(.connectivity()))
    #expect(
      classify(CancellationError(), sent: 1)
        == .fail(.unknownOutcome()))
  }

  @Test("The upload filename follows the title unless the original name is asked for")
  func uploadFilename() {
    var record = PendingImportRecord(serverId: UUID(), origin: .app)
    let file = PendingImportFileRecord(
      importId: record.id, position: 0, originalFilename: "IMG_0042.HEIC",
      storedName: "x.HEIC", byteSize: 1, type: "public.heic")
    func filename(files: Int = 1) -> String {
      PendingImport(record: record, files: Array(repeating: file, count: files)).uploadFilename()
    }

    #expect(filename() == "IMG_0042.HEIC")
    record.metadata.title = "Tax return 2026"
    #expect(filename() == "Tax return 2026.HEIC")
    #expect(filename(files: 2) == "Tax return 2026.pdf")
    record.metadata.useOriginalFilename = true
    #expect(filename() == "IMG_0042.HEIC")
    #expect(filename(files: 2) == "IMG_0042.pdf")
  }
}
