import DataModel
import Foundation
import Networking
import Persistence
import os

/// Uploads queued imports, one at a time per server, in the order saved.
///
/// The engine holds no queue of its own: the `pending_import` rows are the
/// queue, and every step is a transition written through ``ImportStore``. Any
/// process with the database, the app or the Share Extension, continues from
/// the rows with ``kick()``.
///
/// The app hands its uploads to ``ImportUploadTransfers``, where they go on
/// without the process; ``kick()`` picks up those an earlier process started.
/// Without one, as in the Share Extension, an upload ends with its process.
///
/// What is retried without the user:
/// - An attempt that did not reach the server stays `queued` and goes out on
///   a later ``kick()``.
/// - A 401 leaves the import `queued`, marks the server as needing a sign-in,
///   and holds that server's queue until the mark is cleared.
/// - An upload that was interrupted, with its process or by the system, is
///   queued again if the server does not have it.
///
/// Everything else becomes `failed` and waits. An upload whose answer was
/// lost, or that was interrupted, is never sent again before the server was
/// asked whether it arrived: by the file's checksum, then by a recent task
/// under the upload's filename.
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

  public nonisolated let events = Broadcaster<Event>()

  /// Progress of the uploads in flight in this process.
  public nonisolated var progress: [UUID: Progress] { progressBox.withLock { $0 } }
  private nonisolated let progressBox = OSAllocatedUnfairLock<[UUID: Progress]>(initialState: [:])

  private let store: ImportStore
  private let transport: @Sendable (UUID) async throws -> any ImportTransport
  private let transfers: (any ImportUploadTransfers)?
  private let recoversInterrupted: Bool
  private let isOnline: @Sendable () async -> Bool
  private let performWork: WorkRunner
  private let now: @Sendable () -> Date
  private let staleAfter: TimeInterval
  private let heartbeatInterval: Duration

  private var workers: [UUID: Task<Void, Never>] = [:]
  /// Servers kicked while their worker was running; it runs once more.
  private var kickedAgain: Set<UUID> = []
  /// Imports this process is uploading or resolving.
  private var claimed: Set<UUID> = []
  private var uploads: [UUID: Task<UUID?, any Error>] = [:]
  /// Claimed imports whose transfer an earlier process or ``cancelAll()`` left
  /// running, by server, for the server's worker to follow.
  private var leftRunning: [UUID: [PendingImport]] = [:]
  /// Kicks again once an `uploading` row found alive may have gone stale.
  private var recheck: Task<Void, Never>?
  /// Set by ``cancelAll()``: the workers end after their current import.
  private var stopped = false

  /// - Parameters:
  ///   - transport: the server calls for a server id.
  ///   - transfers: sends the uploads outside the process; `nil` sends them
  ///     through the transport.
  ///   - recoversInterrupted: whether this process resolves the uploads
  ///     another one left behind. Not for the Share Extension, which cannot
  ///     see what the app has running in `transfers`.
  ///   - isOnline: whether an attempt is worth making. The default reads the
  ///     process-wide path status, which is unknown, and so online, where no
  ///     monitor runs.
  ///   - staleAfter: how old the heartbeat of an `uploading` row must be
  ///     before its process counts as gone.
  ///   - heartbeatInterval: how often an upload in flight stamps its row.
  public init(
    store: ImportStore,
    transport: @escaping @Sendable (UUID) async throws -> any ImportTransport,
    transfers: (any ImportUploadTransfers)? = nil,
    recoversInterrupted: Bool = true,
    isOnline: @escaping @Sendable () async -> Bool = {
      NetworkPathProbe.sample() != .unsatisfied
    },
    performWork: @escaping WorkRunner = { await $0() },
    staleAfter: TimeInterval = 30,
    heartbeatInterval: Duration = .seconds(10),
    now: @escaping @Sendable () -> Date = { .now }
  ) {
    self.store = store
    self.transport = transport
    self.transfers = transfers
    self.recoversInterrupted = recoversInterrupted
    self.isOnline = isOnline
    self.performWork = performWork
    self.staleAfter = staleAfter
    self.heartbeatInterval = heartbeatInterval
    self.now = now
  }

  // MARK: - Driving

  /// Picks up the uploads that went on without the process, resolves those a
  /// dead process left behind, then starts uploading what is queued. Call it at launch, after saving imports, when the app
  /// comes to the foreground, when the network returns and after a sign-in.
  /// Returns once the workers are started, not when they finish.
  public func kick() async {
    stopped = false
    let performWork = performWork
    await performWork {
      await self.reattach()
      if self.recoversInterrupted { await self.recoverInterrupted() }
    }
    let queued = (try? await store.database.pendingImports(states: [.queued])) ?? []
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
  /// until the next ``kick()``. Uploads handed to ``ImportUploadTransfers`` go
  /// on; the others are stopped.
  ///
  /// The workers are left to record how their upload ended. If the database
  /// is suspended before they can, the row stays `uploading` and the next
  /// ``kick()`` resolves it like any interrupted upload.
  public func cancelAll() {
    stopped = true
    recheck?.cancel()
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

  /// Follows the server's uploads that are already running, then uploads its
  /// queued imports in order until none is left or one is postponed. A
  /// postponed import stays first in line, so going on would send later ones
  /// ahead of it.
  private func drain(_ serverID: UUID) async {
    while !stopped, let pending = leftRunning[serverID]?.first {
      leftRunning[serverID]?.removeFirst()
      if leftRunning[serverID]?.isEmpty == true { leftRunning[serverID] = nil }
      await follow(pending)
      claimed.remove(pending.id)
    }
    while !stopped {
      guard await isOnline(), !needsSignIn(serverID),
        let next = try? await store.database.nextQueuedPendingImport(serverID: serverID),
        await upload(next)
      else { return }
    }
  }

  private func needsSignIn(_ serverID: UUID) -> Bool {
    (try? store.database.connection(id: serverID))?.needsAuth ?? false
  }

  // MARK: - Uploading

  /// - Returns: whether the worker goes on to the next import.
  private func upload(_ pending: PendingImport) async -> Bool {
    let id = pending.id
    let serverID = pending.record.serverId
    let filename = pending.uploadFilename
    // The claim. It fails when another process took the import first or the
    // user discarded it, and then the import is not this worker's.
    guard await apply(.beginUpload(filename: filename), to: id) else { return true }
    claimed.insert(id)
    let heartbeat = Task { await self.beat(id) }
    defer {
      heartbeat.cancel()
      claimed.remove(id)
    }

    let payload: URL
    do {
      payload = try store.files.preparePayload(for: pending)
    } catch {
      Logger.shared.error("Could not prepare import \(id) for upload: \(error)")
      let failure = ImportFailure(
        kind: .preparation, message: error.localizedDescription, serverReached: false)
      await apply(.fail(failure), to: id)
      return true
    }

    let transport: any ImportTransport
    do {
      transport = try await self.transport(serverID)
    } catch {
      return await settle(id, serverID: serverID, error: error, bytesSent: 0)
    }

    // An earlier attempt may have arrived. `pending` still holds that
    // attempt's filename and start, which the claim replaced on the row.
    if pending.record.errorKind == .unknownOutcome {
      switch await findArrival(of: pending, payload: payload, transport: transport) {
      case .document(let documentID):
        await apply(.consume(documentID: documentID, duplicateOf: nil), to: id)
        return true
      case .task(let taskUUID):
        await apply(.accept(taskUUID: taskUUID), to: id)
        return true
      case .notFound:
        break
      case .undetermined(let error):
        return await settleUndetermined(id, serverID: serverID, error: error)
      }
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
          return await follow(pending)
        }
      } catch {
        store.files.removeUploadBody(importID: id)
        return await settle(id, serverID: serverID, error: error, bytesSent: 0)
      }
    }

    let (result, bytesSent) = await run(id, serverID: serverID) { progress in
      try await transport.upload(
        document: pending.protoDocument, file: payload, filename: filename, progress: progress)
    }
    switch result {
    case .success(let taskUUID):
      await apply(.accept(taskUUID: taskUUID), to: id)
      return true
    case .failure(let error):
      return await settle(id, serverID: serverID, error: error, bytesSent: bytesSent)
    }
  }

  /// Waits for an upload in ``transfers`` and records how it ended. If the
  /// wait is stopped the import stays `uploading`, for the next ``kick()``.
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
      await apply(.accept(taskUUID: taskUUID), to: id)
      return true
    case .failure(let error) where error is ImportTransferInterrupted:
      // The row was read before the claim if this process started the upload.
      if let current = try? await store.database.pendingImport(id: id) {
        await recover(current)
      }
      // Not sent again right away, in case the system keeps stopping it.
      return false
    case .failure(let error):
      return await settle(id, serverID: serverID, error: error, bytesSent: bytesSent)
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

  /// Records a failed attempt.
  /// - Returns: whether the worker goes on to the next import.
  private func settle(
    _ id: UUID, serverID: UUID, error: any Error, bytesSent: Int64
  ) async -> Bool {
    switch ImportUploadOutcome.classify(error, bytesSent: bytesSent) {
    case .postpone(let failure):
      if failure.kind == .unauthorized {
        markNeedsSignIn(serverID)
      }
      await apply(.postpone(failure), to: id)
      return false
    case .fail(let failure):
      await apply(.fail(failure), to: id)
      return true
    }
  }

  /// Records that the server could not be asked whether an earlier attempt
  /// arrived. The import keeps its unknown outcome either way, so the
  /// question is asked again before the next upload.
  private func settleUndetermined(_ id: UUID, serverID: UUID, error: any Error) async -> Bool {
    let outcome = ImportUploadOutcome.classify(error, bytesSent: 0)
    var failure = ImportFailure(kind: .unknownOutcome, serverReached: true)
    switch outcome {
    case .postpone(let cause):
      if cause.kind == .unauthorized {
        markNeedsSignIn(serverID)
      }
      failure.message = cause.message
      await apply(.postpone(failure), to: id)
      return false
    case .fail(let cause):
      failure.message = cause.message
      failure.status = cause.status
      await apply(.fail(failure), to: id)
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
  private func beat(_ id: UUID) async {
    let now = now
    while !Task.isCancelled {
      try? await Task.sleep(for: heartbeatInterval)
      guard !Task.isCancelled else { return }
      _ = try? await store.database.updatePendingImport(id: id) { record in
        guard record.state == .uploading else { return }
        record.heartbeatAt = now()
      }
    }
  }

  /// Applies a transition and announces it. A transition the row no longer
  /// allows is dropped: the import was discarded, or another writer moved it.
  @discardableResult
  private func apply(_ transition: ImportTransition, to id: UUID) async -> Bool {
    do {
      let record = try await store.apply(transition, to: id)
      events.emit(.changed(importID: id, state: record.state))
      return true
    } catch {
      Logger.shared.info(
        "Import \(id) did not take \(transition.name, privacy: .public): \(error)")
      return false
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
      if let lastSign, case let left = staleAfter - now().timeIntervalSince(lastSign), left > 0 {
        nextCheck = min(nextCheck ?? left, left)
        continue
      }
      claimed.insert(pending.id)
      await recover(pending)
      claimed.remove(pending.id)
    }
    recheck?.cancel()
    recheck = nextCheck.map { delay in
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled else { return }
        await self?.kick()
      }
    }
  }

  /// Asks the server whether an interrupted upload arrived, and queues the
  /// import again if it did not. While the server cannot be asked the row
  /// stays as it is, for a later ``kick()``.
  private func recover(_ pending: PendingImport) async {
    let id = pending.id
    let serverID = pending.record.serverId
    guard let payload = store.files.existingPayload(for: pending) else {
      // The body was never built, so nothing was sent.
      let failure = ImportFailure(kind: .connectivity, serverReached: false)
      await apply(.postpone(failure), to: id)
      return
    }
    guard await isOnline(), !needsSignIn(serverID),
      let transport = try? await transport(serverID)
    else { return }

    switch await findArrival(of: pending, payload: payload, transport: transport) {
    case .document(let documentID):
      await apply(.consume(documentID: documentID, duplicateOf: nil), to: id)
    case .task(let taskUUID):
      await apply(.accept(taskUUID: taskUUID), to: id)
    case .notFound:
      await apply(.postpone(ImportFailure(kind: .unknownOutcome, serverReached: true)), to: id)
    case .undetermined(let error):
      if case .postpone(let failure) = ImportUploadOutcome.classify(error, bytesSent: 0),
        failure.kind == .unauthorized
      {
        markNeedsSignIn(serverID)
      }
    }
  }

  private enum Arrival {
    case document(UInt)
    case task(UUID)
    case notFound
    case undetermined(any Error)
  }

  /// Asks the server, best effort, whether the last upload of `pending`
  /// arrived: a document with the payload's checksum, or a recent task under
  /// the upload's filename created since the upload started.
  private func findArrival(
    of pending: PendingImport, payload: URL, transport: any ImportTransport
  ) async -> Arrival {
    do {
      for checksum in try ImportChecksum.candidates(of: payload) {
        if let documentID = try await transport.documentID(checksum: checksum) {
          return .document(documentID)
        }
      }
      guard let filename = pending.record.uploadFilename,
        let started = pending.record.uploadStartedAt
      else { return .notFound }
      let earliest = started.addingTimeInterval(-Self.taskMatchSlack)
      let match = try await transport.recentTasks()
        .filter { $0.taskFileName == filename && ($0.dateCreated ?? .distantPast) >= earliest }
        .max { ($0.dateCreated ?? .distantPast) < ($1.dateCreated ?? .distantPast) }
      return match.map { .task($0.taskId) } ?? .notFound
    } catch {
      return .undetermined(error)
    }
  }
}
