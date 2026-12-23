import DataModel
import Foundation
import Networking
import Persistence
import os

/// Uploads queued imports, one at a time per server, in the order saved.
///
/// The engine holds no queue of its own: the `pending_import` rows are the
/// queue, and every step is a transition written through ``ImportStore``. The
/// app owns the queue: it continues from the rows with ``kick(for:)``. The
/// Share Extension only uploads what it saved itself, and leaves to the app
/// what it could not send.
///
/// An import is taken only while no process sends another one of its server.
/// The heartbeat on its row tells, so an upload that goes on while the app is
/// suspended does not keep the Share Extension from sending.
///
/// The app hands its uploads to ``ImportUploadTransfers``, where they go on
/// without the process; ``kick(for:)`` picks up those an earlier process started.
/// Without one, as in the Share Extension, an upload ends with its process.
///
/// What is retried without the user:
/// - An attempt that did not reach the server stays `queued` and goes out on
///   a later ``kick(for:)``.
/// - A 401 leaves the import `queued`, marks the server as needing a sign-in,
///   and holds that server's queue until the mark is cleared.
/// - An upload that was interrupted, with its process or by the system, is
///   queued again if the server does not have it.
///
/// Everything else becomes `failed` and waits. An upload whose answer was
/// lost, or that was interrupted, is never sent again before the server was
/// asked whether it arrived, by the file's checksum. A task running under the
/// upload's filename may be the upload's: the import then stays `queued`, others
/// go ahead of it, and the server is asked again until the task has ended.
public actor ImportUploadEngine {
  public struct Progress: Sendable, Equatable {
    public let importID: UUID
    public let serverID: UUID
    /// Body bytes handed to the transport, and the body's length.
    public let sentBytes: Int64
    public let totalBytes: Int64
  }

  public enum Event: Sendable, Equatable {
    case progress(Progress)
    /// The engine took an import to `state`.
    case changed(importID: UUID, state: PendingImportRecord.State)
  }

  /// Runs a piece of the engine's work. The app passes the database
  /// suspension's `performBackgroundWork`, so the writer stays open while an
  /// upload runs in the background.
  public typealias WorkRunner = @Sendable (@escaping @Sendable () async -> Void) async -> Void

  /// How far before the upload's start a task of the same filename may have
  /// been created and still count as that upload's: the two clocks differ.
  static let taskMatchSlack: TimeInterval = 300

  /// How long an import waits for a running task that may be its lost upload's
  /// before it fails, so that the user decides.
  static let taskPatience: TimeInterval = 600

  public nonisolated let events = Broadcaster<Event>()

  /// Progress of the uploads in flight in this process.
  public nonisolated var progress: [UUID: Progress] { progressBox.withLock { $0 } }
  private nonisolated let progressBox = OSAllocatedUnfairLock<[UUID: Progress]>(initialState: [:])

  private let store: ImportStore
  private let transport: @Sendable (UUID) async throws -> any ImportTransport
  private let transfers: (any ImportUploadTransfers)?
  private let ownsQueue: Bool
  private let isOnline: @Sendable () async -> Bool
  private let performWork: WorkRunner
  private let now: @Sendable () -> Date
  private let staleAfter: TimeInterval
  private let heartbeatInterval: Duration
  private let taskCheckInterval: TimeInterval
  private let lookupRetryInterval: TimeInterval

  /// The imports ``kick(for:)`` was given, which are all this process uploads
  /// if it does not own the queue.
  private var given: Set<UUID> = []
  private var workers: [UUID: Task<Void, Never>] = [:]
  /// Servers kicked while their worker was running; it runs once more.
  private var kickedAgain: Set<UUID> = []
  /// Imports this process is uploading or resolving.
  private var claimed: Set<UUID> = []
  private var uploads: [UUID: Task<UUID?, any Error>] = [:]
  /// Claimed imports whose transfer an earlier process or ``cancelAll()`` left
  /// running, by server, for the server's worker to follow.
  private var leftRunning: [UUID: [PendingImport]] = [:]
  /// Kicks again once an upload of another process may have ended or died, the
  /// task that may be a lost upload's may have ended, or the server may be
  /// reached again to ask about one.
  private var recheck: (due: ContinuousClock.Instant, task: Task<Void, Never>)?
  /// Set by ``cancelAll()``: the workers end after their current import.
  private var stopped = false

  /// - Parameters:
  ///   - transport: the server calls for a server id.
  ///   - transfers: sends the uploads outside the process; `nil` sends them
  ///     through the transport.
  ///   - ownsQueue: whether this process uploads everything queued and
  ///     resolves the uploads another one left behind. Not for the Share
  ///     Extension, which cannot see what the app has running in `transfers`.
  ///   - isOnline: whether an attempt is worth making. The default reads the
  ///     process-wide path status, which is unknown, and so online, where no
  ///     monitor runs.
  ///   - staleAfter: how old the heartbeat of an `uploading` row must be
  ///     before its process counts as gone.
  ///   - heartbeatInterval: how often an upload in flight stamps its row.
  ///   - taskCheckInterval: how long to wait before asking again whether a
  ///     task that may be a lost upload's has ended.
  ///   - lookupRetryInterval: how long to wait before asking about a lost
  ///     upload again if the server could not be reached.
  public init(
    store: ImportStore,
    transport: @escaping @Sendable (UUID) async throws -> any ImportTransport,
    transfers: (any ImportUploadTransfers)? = nil,
    ownsQueue: Bool = true,
    isOnline: @escaping @Sendable () async -> Bool = {
      NetworkPathProbe.sample() != .unsatisfied
    },
    performWork: @escaping WorkRunner = { await $0() },
    staleAfter: TimeInterval = 30,
    heartbeatInterval: Duration = .seconds(10),
    taskCheckInterval: TimeInterval = 10,
    lookupRetryInterval: TimeInterval = 60,
    now: @escaping @Sendable () -> Date = { .now }
  ) {
    self.store = store
    self.transport = transport
    self.transfers = transfers
    self.ownsQueue = ownsQueue
    self.isOnline = isOnline
    self.performWork = performWork
    self.staleAfter = staleAfter
    self.heartbeatInterval = heartbeatInterval
    self.taskCheckInterval = taskCheckInterval
    self.lookupRetryInterval = lookupRetryInterval
    self.now = now
  }

  // MARK: - Driving

  /// Picks up the uploads that went on without the process, resolves those a
  /// dead process left behind, then starts uploading what is queued. Call it at
  /// launch, after saving imports, when the app comes to the foreground, when
  /// the network returns and after a sign-in. Returns once the workers are
  /// started, not when they finish.
  /// - Parameter ids: the imports just queued. Without the queue, only those of
  ///   this and earlier calls are uploaded.
  public func kick(for ids: [UUID] = []) async {
    stopped = false
    if !ownsQueue { given.formUnion(ids) }
    let performWork = performWork
    await performWork {
      await self.reattach()
      if self.ownsQueue { await self.recoverInterrupted() }
    }
    let queued = ((try? await store.database.pendingImports(states: [.queued])) ?? [])
      .filter { ownsQueue || given.contains($0.id) }
    for serverID in Set(queued.map(\.record.serverId)).union(leftRunning.keys) {
      startWorker(serverID)
    }
  }

  /// Waits for the workers running now, and those they restart, to finish.
  public func waitUntilIdle() async {
    while let worker = workers.values.first {
      await worker.value
    }
  }

  /// Like ``waitUntilIdle()``, but for no longer than `limit`.
  public func waitUntilIdle(limit: Duration) async {
    let deadline = ContinuousClock.now + limit
    while !workers.isEmpty, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  /// Stops the upload of an import in flight, for a discard.
  public func cancelUpload(_ importID: UUID) async {
    uploads[importID]?.cancel()
    await transfers?.cancel(importID: importID)
  }

  /// Stops the work, when background time runs out, and starts no other
  /// until the next ``kick(for:)``. Uploads handed to ``ImportUploadTransfers`` go
  /// on; the others are stopped.
  ///
  /// The workers are left to record how their upload ended. If the database
  /// is suspended before they can, the row stays `uploading` and the next
  /// ``kick(for:)`` resolves it like any interrupted upload.
  public func cancelAll() {
    stopped = true
    cancelRecheck()
    kickedAgain.removeAll()
    for upload in uploads.values {
      upload.cancel()
    }
  }

  private func startWorker(_ serverID: UUID) {
    guard workers[serverID] == nil else {
      kickedAgain.insert(serverID)
      return
    }
    let performWork = performWork
    workers[serverID] = Task {
      await performWork { await self.drain(serverID) }
      self.workerFinished(serverID)
    }
  }

  private func workerFinished(_ serverID: UUID) {
    workers[serverID] = nil
    if kickedAgain.remove(serverID) != nil {
      startWorker(serverID)
    }
  }

  /// Follows the server's uploads that are already running, then takes each of
  /// its queued imports once, in order, until one is postponed. A postponed
  /// import stays first in line, so going on would send later ones ahead of it.
  /// One that waits for the outcome of its last upload lets later ones pass.
  private func drain(_ serverID: UUID) async {
    while !stopped, let pending = leftRunning[serverID]?.first {
      leftRunning[serverID]?.removeFirst()
      if leftRunning[serverID]?.isEmpty == true { leftRunning[serverID] = nil }
      let heartbeat = Task { await self.beat(pending.record) }
      await follow(pending)
      heartbeat.cancel()
      claimed.remove(pending.id)
    }
    var taken: Set<UUID> = []
    while !stopped {
      guard await isOnline(), !needsSignIn(serverID),
        let next = try? await store.database.nextQueuedPendingImport(
          serverID: serverID, among: ownsQueue ? nil : given, except: taken)
      else { return }
      taken.insert(next.id)
      guard await upload(next) else { return }
    }
  }

  private func needsSignIn(_ serverID: UUID) -> Bool {
    (try? store.database.connection(id: serverID))?.needsAuth ?? false
  }

  // MARK: - Uploading

  /// - Returns: whether the worker goes on to the next import.
  private func upload(_ next: PendingImport) async -> Bool {
    let id = next.id
    let serverID = next.record.serverId
    var pending = next
    if next.record.errorKind == .unknownOutcome {
      switch await resolve(next) {
      case .notFound:
        // As it is now: the user may have changed it meanwhile.
        guard let current = try? await store.database.pendingImport(id: id) else { return true }
        pending = current
      case .settled: return true
      case .unreachable: return false
      }
    }
    // The name depends on the smaller image. If it cannot be made, that fails
    // again below, where the import is this process's to mark as failed.
    if pending.isReduced { try? store.files.prepareReducedImages(of: pending) }
    let filename = store.files.uploadFilename(for: pending)
    do {
      pending.record = try await store.beginUpload(id, filename: filename, staleAfter: staleAfter)
    } catch PendingImportError.serverBusy {
      // Another process sends one. Its end is not announced here.
      if ownsQueue { recheck(after: staleAfter) }
      return false
    } catch  where error is ImportTransitionError || error is PendingImportError {
      // Another process took it first, or the user discarded it.
      return true
    } catch {
      // The write failed, as on a full disk, and so would the next one.
      Logger.shared.error("Could not begin the upload of import \(id): \(error)")
      return false
    }
    claimed.insert(id)
    events.emit(.changed(importID: id, state: .uploading))
    let heartbeat = Task { [record = pending.record] in await self.beat(record) }
    defer {
      heartbeat.cancel()
      claimed.remove(id)
    }
    return await send(pending, filename: filename)
  }

  /// Sends a claimed import and records how that ended.
  /// - Returns: whether the worker goes on to the next import.
  private func send(_ pending: PendingImport, filename: String) async -> Bool {
    let id = pending.id
    let serverID = pending.record.serverId

    let payload: URL
    do {
      payload = try store.files.preparePayload(for: pending)
    } catch {
      Logger.shared.error("Could not prepare import \(id) for upload: \(error)")
      await apply(
        .fail(.preparation(message: error.localizedDescription)), to: pending.record)
      return true
    }

    let transport: any ImportTransport
    do {
      transport = try await self.transport(serverID)
    } catch {
      return await settle(pending.record, error: error, bytesSent: 0)
    }

    if let transfers {
      do {
        let body = store.files.uploadBodyURL(for: id)
        if let request = try await transport.uploadRequest(
          document: pending.protoDocument, file: payload, filename: filename, body: body)
        {
          // Discarded meanwhile, before there was a transfer to cancel.
          guard try await store.database.pendingImport(id: id)?.record.state == .uploading else {
            store.files.removeUploadBody(importID: id)
            return true
          }
          await transfers.start(importID: id, serverID: serverID, request: request, body: body)
          if await isDiscarded(id) {
            await transfers.cancel(importID: id)
          }
          return await follow(pending)
        }
      } catch {
        store.files.removeUploadBody(importID: id)
        return await settle(pending.record, error: error, bytesSent: 0)
      }
    }

    let (result, bytesSent) = await run(id, serverID: serverID) { progress in
      try await transport.upload(
        document: pending.protoDocument, file: payload, filename: filename, progress: progress)
    }
    switch result {
    case .success(let taskUUID):
      await apply(.accept(taskUUID: taskUUID), to: pending.record)
      return true
    case .failure(let error):
      return await settle(pending.record, error: error, bytesSent: bytesSent)
    }
  }

  private func isDiscarded(_ id: UUID) async -> Bool {
    do {
      return try await store.database.pendingImport(id: id) == nil
    } catch {
      return false
    }
  }

  /// Waits for an upload in ``transfers`` and records how it ended. If the
  /// wait is stopped the import stays `uploading`, for the next ``kick(for:)``.
  /// - Returns: whether the worker goes on to the next import.
  @discardableResult
  private func follow(_ pending: PendingImport) async -> Bool {
    guard let transfers else { return true }
    let id = pending.id
    let serverID = pending.record.serverId
    let (result, bytesSent) = await run(id, serverID: serverID) { progress in
      try await transfers.outcome(of: id, progress: progress)
    }
    if case .failure(let error) = result, error is CancellationError {
      return !stopped
    }
    store.files.removeUploadBody(importID: id)
    switch result {
    case .success(let taskUUID):
      await apply(.accept(taskUUID: taskUUID), to: pending.record)
      return true
    case .failure(let error) where error is ImportTransferInterrupted:
      await requeueInterrupted(pending.record)
      // Not sent again right away, in case the system keeps stopping it.
      return false
    case .failure(let error):
      return await settle(pending.record, error: error, bytesSent: bytesSent)
    }
  }

  /// Runs `send` where ``cancelUpload(_:)`` and ``cancelAll()`` reach it, and
  /// announces its progress.
  private func run(
    _ id: UUID, serverID: UUID,
    send: @escaping @Sendable (@escaping @Sendable (Int64, Int64) -> Void) async throws -> UUID?
  ) async -> (result: Result<UUID?, any Error>, bytesSent: Int64) {
    let sent = OSAllocatedUnfairLock<Int64>(initialState: 0)
    let progressBox = progressBox
    let events = events
    let upload = Task {
      try await send { sentBytes, totalBytes in
        sent.withLock { $0 = sentBytes }
        let progress = Progress(
          importID: id, serverID: serverID, sentBytes: sentBytes, totalBytes: totalBytes)
        progressBox.withLock { $0[id] = progress }
        events.emit(.progress(progress))
      }
    }
    uploads[id] = upload
    defer {
      uploads[id] = nil
      progressBox.withLock { $0[id] = nil }
    }
    return (await upload.result, sent.withLock { $0 })
  }

  /// Records that the attempt `record` is at failed.
  /// - Returns: whether the worker goes on to the next import.
  private func settle(
    _ record: PendingImportRecord, error: any Error, bytesSent: Int64
  ) async -> Bool {
    switch ImportUploadOutcome.classify(error, bytesSent: bytesSent) {
    case .postpone(let failure):
      if failure.kind == .unauthorized {
        markNeedsSignIn(record.serverId)
      }
      await apply(.postpone(failure), to: record)
      return false
    case .fail(let failure):
      await apply(.fail(failure), to: record)
      return true
    }
  }

  private func markNeedsSignIn(_ serverID: UUID) {
    do {
      try store.database.setNeedsAuth(true, forConnection: serverID)
    } catch {
      Logger.shared.error("Needs-auth write failed: \(error)")
    }
  }

  /// Stamps the row while its upload runs, so another process sees it alive.
  private func beat(_ claimed: PendingImportRecord) async {
    let now = now
    while !Task.isCancelled {
      try? await Task.sleep(for: heartbeatInterval)
      guard !Task.isCancelled else { return }
      _ = try? await store.database.updatePendingImport(id: claimed.id) { record in
        guard record.state == .uploading, record.attemptCount == claimed.attemptCount
        else { return }
        record.heartbeatAt = now()
      }
    }
  }

  /// Applies what became of the attempt `record` is at and announces it. It is
  /// dropped if the row no longer allows it: the import was discarded, or
  /// another process took this one for dead and moved it, possibly to a new
  /// attempt.
  private func apply(_ transition: ImportTransition, to record: PendingImportRecord) async {
    let id = record.id
    do {
      let changed = try await store.apply(transition, to: id, attempt: record.attemptCount)
      events.emit(.changed(importID: id, state: changed.state))
    } catch {
      Logger.shared.info(
        "Import \(id) did not take \(transition.name, privacy: .public): \(error)")
    }
  }

  // MARK: - Interrupted uploads

  /// Claims the transfers this process does not follow yet, for the workers,
  /// and cancels those whose import is gone.
  private func reattach() async {
    guard let transfers else { return }
    for id in await transfers.importIDs() {
      let pending: PendingImport?
      do {
        pending = try await store.database.pendingImport(id: id)
      } catch {
        continue
      }
      if let pending {
        if claimed.contains(id) { continue }
        if pending.record.state == .uploading {
          claimed.insert(id)
          leftRunning[pending.record.serverId, default: []].append(pending)
          continue
        }
      }
      await transfers.cancel(importID: id)
      store.files.removeUploadBody(importID: id)
    }
  }

  /// Resolves the `uploading` rows no live process is sending: those not
  /// claimed here whose heartbeat is older than `staleAfter`. A row younger
  /// than that is looked at again once it is.
  private func recoverInterrupted() async {
    var nextCheck: TimeInterval?
    let uploading = (try? await store.database.pendingImports(states: [.uploading])) ?? []
    for pending in uploading where !claimed.contains(pending.id) {
      let lastSign = pending.record.heartbeatAt ?? pending.record.uploadStartedAt
      // One from the future is from before the clock was set back.
      if let lastSign, case let age = now().timeIntervalSince(lastSign), abs(age) < staleAfter {
        nextCheck = min(nextCheck ?? .infinity, staleAfter - age)
        continue
      }
      await requeueInterrupted(pending.record)
    }
    cancelRecheck()
    if let nextCheck { recheck(after: nextCheck) }
  }

  /// Kicks again after `delay`, or earlier if that is already planned.
  private func recheck(after delay: TimeInterval) {
    let due = ContinuousClock.now + .seconds(delay)
    if let recheck, recheck.due <= due { return }
    cancelRecheck()
    let task = Task { [weak self] in
      try? await Task.sleep(until: due, clock: .continuous)
      guard !Task.isCancelled else { return }
      await self?.recheckNow()
    }
    recheck = (due, task)
  }

  private func cancelRecheck() {
    recheck?.task.cancel()
    recheck = nil
  }

  private func recheckNow() async {
    // Or the kick would cancel the task it runs in.
    recheck = nil
    await kick()
  }

  /// Queues an interrupted upload again. It may have arrived, which is asked
  /// before it is sent.
  private func requeueInterrupted(_ record: PendingImportRecord) async {
    await apply(.postpone(.unknownOutcome()), to: record)
  }

  private enum Resolution {
    /// The server does not have the last upload, so it can be sent again.
    case notFound
    /// Nothing is to be sent now, and the next import can go ahead. The import
    /// is still `queued` if a task that may be its upload's is running.
    case settled
    /// The server cannot be asked. The import stays as it is.
    case unreachable
  }

  /// Settles what became of the last upload of `pending`, whose outcome is
  /// unknown, while the import stays `queued`.
  private func resolve(_ pending: PendingImport) async -> Resolution {
    let record = pending.record
    let serverID = record.serverId
    do {
      let payload = try store.files.preparePayload(for: pending)
      let transport = try await transport(serverID)
      switch try await findArrival(of: pending, payload: payload, transport: transport) {
      case .document(let documentID):
        await apply(.consume(documentID: documentID, duplicateOf: nil), to: record)
        return .settled
      // Nothing touches the row while it waits. A wait that began in the future
      // is from before the clock was set back.
      case .task where abs(now().timeIntervalSince(record.updatedAt)) < Self.taskPatience:
        if ownsQueue { recheck(after: taskCheckInterval) }
        return .settled
      case .task:
        await apply(.fail(.unknownOutcome()), to: record)
        return .settled
      case nil:
        return .notFound
      }
    } catch {
      switch ImportUploadOutcome.classify(error, bytesSent: 0) {
      case .postpone(let failure):
        if failure.kind == .unauthorized {
          markNeedsSignIn(serverID)
        } else if ownsQueue {
          recheck(after: lookupRetryInterval)
        }
        return .unreachable
      case .fail(let failure):
        await apply(.fail(failure), to: record)
        return .settled
      }
    }
  }

  private enum Arrival {
    case document(UInt)
    /// A task that may be the upload's is still running.
    case task
  }

  /// Asks the server whether the last upload of `pending` arrived: a document
  /// with the payload's checksum, or a task still running under the upload's
  /// filename, created since the upload started and not another import's.
  ///
  /// The tasks are read first, so the document of one that had ended by then is
  /// found by its checksum. A task that ended without it was not this upload's,
  /// or failed, and does not count.
  private func findArrival(
    of pending: PendingImport, payload: URL, transport: any ImportTransport
  ) async throws -> Arrival? {
    let tasks = try await transport.recentTasks()
    for file in store.files.possiblePayloads(for: pending) {
      if let documentID = try await transport.documentID(of: file) {
        return .document(documentID)
      }
    }
    guard let filename = pending.record.uploadFilename,
      let started = pending.record.uploadStartedAt
    else { return nil }
    let earliest = started.addingTimeInterval(-Self.taskMatchSlack)
    let others = Set(
      try await store.database.pendingImports(serverID: pending.record.serverId)
        .compactMap(\.record.taskUuid))
    let isRunning = tasks.contains { task in
      guard task.isActive, task.taskFileName == filename, !others.contains(task.taskId),
        let created = task.dateCreated
      else { return false }
      return created >= earliest
    }
    return isRunning ? .task : nil
  }
}
