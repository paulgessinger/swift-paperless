import DataModel
import Foundation
import Networking
import Persistence
import os

/// Follows the server tasks of accepted imports to their end.
///
/// The task is looked up by the UUID the upload returned, not in the list of
/// unacknowledged tasks, so one acknowledged in the web UI is still found.
///
/// | Task | Import becomes |
/// |---|---|
/// | `SUCCESS` | `consumed`, with the document id, and `duplicateOf` if the server kept a duplicate with a warning |
/// | `FAILURE` naming a duplicate | `rejected`, kind `duplicate`, with the existing document's id |
/// | `FAILURE`, `REVOKED` | `rejected`, kind `processing` |
/// | pending, started, retrying, or not found | stays `accepted` |
///
/// A task the import only adopted, see ``ImportTransition/adopt(taskUUID:)``, may
/// be another upload's. When it ends, the file's checksum tells: the import is
/// `consumed` with the document found, or else queued again.
///
/// An import that stays `accepted` is never uploaded again from here. One
/// whose task still has no end after ``unconfirmedAfter`` is "unconfirmed":
/// it is shown to the user, and ``follow()`` stops waiting for it.
public actor ImportTaskReconciler {
  /// How long after acceptance a task without an end counts as unconfirmed.
  public static let unconfirmedAfter: TimeInterval = 600

  private let store: ImportStore
  private let transport: @Sendable (UUID) async throws -> any ImportTransport
  private let requeued: @Sendable () async -> Void
  private let performWork: ImportUploadEngine.WorkRunner
  private let now: @Sendable () -> Date
  private let pollInterval: Duration

  private var following: Task<Void, Never>?
  private var followAgain = false

  /// - Parameter requeued: called when an import went back to the queue.
  public init(
    store: ImportStore,
    transport: @escaping @Sendable (UUID) async throws -> any ImportTransport,
    requeued: @escaping @Sendable () async -> Void = {},
    performWork: @escaping ImportUploadEngine.WorkRunner = { await $0() },
    pollInterval: Duration = .seconds(3),
    now: @escaping @Sendable () -> Date = { .now }
  ) {
    self.store = store
    self.transport = transport
    self.requeued = requeued
    self.performWork = performWork
    self.pollInterval = pollInterval
    self.now = now
  }

  /// Whether `record` is accepted and has waited for its task's end longer
  /// than ``unconfirmedAfter``.
  public static func isUnconfirmed(_ record: PendingImportRecord, now: Date) -> Bool {
    guard record.state == .accepted, let acceptedAt = record.acceptedAt else { return false }
    return now.timeIntervalSince(acceptedAt) >= unconfirmedAfter
  }

  // MARK: - Driving

  /// Polls until no accepted import is still within ``unconfirmedAfter``, or
  /// a server cannot be asked. Call it when an upload was accepted, at launch
  /// and when the app comes to the foreground. A call while a poll is running
  /// makes that poll run once more instead of starting a second.
  public func follow() {
    guard following == nil else {
      followAgain = true
      return
    }
    following = Task {
      await self.poll()
      self.followEnded()
    }
  }

  /// Stops polling, when the app leaves the foreground.
  public func stop() {
    followAgain = false
    following?.cancel()
  }

  /// Waits until the poll running now, and one it restarts, has ended.
  public func waitUntilIdle() async {
    while let following {
      await following.value
    }
  }

  private func followEnded() {
    following = nil
    if followAgain {
      followAgain = false
      follow()
    }
  }

  private func poll() async {
    let performWork = performWork
    while !Task.isCancelled {
      let waiting = OSAllocatedUnfairLock(initialState: false)
      await performWork {
        let result = await self.reconcile()
        waiting.withLock { $0 = result }
      }
      guard waiting.withLock({ $0 }) else { return }
      try? await Task.sleep(for: pollInterval)
    }
  }

  // MARK: - One pass

  /// Asks each server once for the tasks of its accepted imports and applies
  /// what ended.
  /// - Returns: whether an import is still waiting for a task that may end
  ///   soon: accepted, not unconfirmed, on a server that could be asked.
  @discardableResult
  public func reconcile() async -> Bool {
    let accepted = (try? await store.database.pendingImports(states: [.accepted])) ?? []
    var waiting = false
    for (serverID, imports) in Dictionary(grouping: accepted, by: \.record.serverId) {
      do {
        let transport = try await transport(serverID)
        for pending in imports {
          if try await !resolve(pending, transport: transport),
            !Self.isUnconfirmed(pending.record, now: now())
          {
            waiting = true
          }
        }
      } catch {
        // The rest of this server's imports would fail the same way.
        Logger.shared.info("Could not follow the import tasks of a server: \(error)")
      }
    }
    return waiting
  }

  /// - Returns: whether the import left `accepted`.
  private func resolve(_ pending: PendingImport, transport: any ImportTransport) async throws
    -> Bool
  {
    guard let taskUUID = pending.record.taskUuid,
      let task = try await transport.task(uuid: taskUUID)
    else { return false }

    if pending.record.errorKind == .unknownOutcome {
      guard !task.isActive, task.status != .UNKNOWN,
        let payload = store.files.existingPayload(for: pending)
      else { return false }
      if let documentID = try await transport.documentID(of: payload) {
        return await apply(.consume(documentID: documentID, duplicateOf: nil), to: pending.id)
      }
      let failure = ImportFailure(kind: .unknownOutcome, serverReached: true)
      guard await apply(.postpone(failure), to: pending.id) else { return false }
      await requeued()
      return true
    }

    switch task.status {
    case .SUCCESS:
      // Servers before the task list envelope name the document as text.
      guard let documentID = task.createdDocumentId ?? task.relatedDocument.flatMap(UInt.init)
      else { return false }
      return await apply(
        .consume(documentID: documentID, duplicateOf: task.duplicateDocumentId), to: pending.id)
    case .FAILURE, .REVOKED:
      let failure = ImportFailure(
        kind: task.duplicateDocumentId == nil ? .processing : .duplicate,
        message: task.result, serverReached: true)
      return await apply(.reject(failure, duplicateOf: task.duplicateDocumentId), to: pending.id)
    case .PENDING, .STARTED, .RETRY, .UNKNOWN:
      return false
    }
  }

  /// - Returns: whether the import is no longer `accepted`.
  private func apply(_ transition: ImportTransition, to id: UUID) async -> Bool {
    do {
      try await store.apply(transition, to: id)
      return true
    } catch {
      Logger.shared.info(
        "Import \(id) did not take \(transition.name, privacy: .public): \(error)")
      // Discarded, or resolved by another writer. Any other error is a failed
      // write, after which the import is still to be resolved.
      return error is ImportTransitionError || error is PendingImportError
    }
  }
}
