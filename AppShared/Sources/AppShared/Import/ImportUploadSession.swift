import Common
import Foundation
import Networking
import os

/// Uploads that outlive the process that started them, by import.
///
/// The seam between ``ImportUploadEngine`` and the background session, so
/// tests can stand in for the system.
public protocol ImportUploadTransfers: Sendable {
  /// Hands the upload to the system. `body` has to stay until it ended.
  func start(importID: UUID, serverID: UUID, request: URLRequest, body: URL) async

  /// The imports whose upload is running, or ended without anyone having
  /// asked for its outcome through ``outcome(of:progress:)``.
  func importIDs() async -> Set<UUID>

  /// Waits for an upload to end and forgets it. `progress` is called at once
  /// with what was sent so far, if anything was.
  ///
  /// Cancelling the caller only ends the wait, with a `CancellationError`:
  /// the upload goes on, and its outcome can be asked for again.
  /// - Returns: the id of the server's task, as
  ///   ``ImportTransport/upload(document:file:filename:progress:)``.
  /// - Throws: ``ImportTransferInterrupted`` if the upload was stopped.
  func outcome(
    of importID: UUID, progress: @escaping @Sendable (_ sent: Int64, _ total: Int64) -> Void
  ) async throws -> UUID?

  /// Stops an upload and forgets it.
  func cancel(importID: UUID) async
}

/// An upload the system stopped, or knows nothing of: the user swiped the app
/// away, or the session was lost. The server may have the document.
public struct ImportTransferInterrupted: Error {}

/// The app's uploads on a background `URLSession`: the system sends them
/// while the app is suspended or after it was terminated, and hands them back
/// to the next process that creates the session. Swiping the app away stops
/// them.
///
/// One instance per app process. The Share Extension never builds one, so
/// only the app owns the session's identifier.
public final class ImportUploadSession: ImportUploadTransfers {
  public static let sessionIdentifier = "com.paulgessinger.swift-paperless.uploads"

  /// How long the system tries before an upload fails.
  static let resourceTimeout: TimeInterval = 24 * 3600

  private let delegate: Delegate
  private let session: URLSession

  /// - Parameters:
  ///   - identityName: the client-certificate identity of a server, read on
  ///     the session's queue.
  ///   - makeSession: a test's session in place of the background one.
  public init(
    identityName: @escaping @Sendable (UUID) -> String?,
    makeSession: (URLSessionDataDelegate) -> URLSession = ImportUploadSession.makeBackgroundSession
  ) {
    delegate = Delegate(identityName: identityName)
    session = makeSession(delegate)
  }

  public static func makeBackgroundSession(delegate: URLSessionDataDelegate) -> URLSession {
    let configuration = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
    configuration.isDiscretionary = false
    configuration.sessionSendsLaunchEvents = true
    configuration.timeoutIntervalForResource = resourceTimeout
    return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
  }

  public func start(importID: UUID, serverID: UUID, request: URLRequest, body: URL) async {
    await cancel(importID: importID)
    // Discarded meanwhile. The session raises an exception for a missing file.
    guard FileManager.default.fileExists(atPath: body.path) else { return }
    let task = session.uploadTask(with: request, fromFile: body)
    task.taskDescription = TransferID(importID: importID, serverID: serverID).description
    delegate.adopt(task)
    task.resume()
  }

  public func importIDs() async -> Set<UUID> {
    await adoptRunning()
    return delegate.importIDs
  }

  public func outcome(
    of importID: UUID, progress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws -> UUID? {
    let waiter = UUID()
    let ended = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        delegate.wait(
          for: importID, waiter: waiter, progress: progress, continuation: continuation)
        // A cancellation before the wait was registered found nothing to end.
        if Task.isCancelled { delegate.stopWaiting(for: importID, waiter: waiter) }
      }
    } onCancel: {
      delegate.stopWaiting(for: importID, waiter: waiter)
    }
    if let error = ended.error {
      throw Self.isInterruption(error)
        ? ImportTransferInterrupted()
        : RequestError.normalizingTransportFailure(error, path: NetworkPathProbe.sample())
    }
    return try UploadResponse.taskUUID(data: ended.data, response: ended.response)
  }

  public func cancel(importID: UUID) async {
    await adoptRunning()
    delegate.remove(importID)?.cancel()
  }

  /// Waits, up to `limit`, for the system to have delivered the events it
  /// launched or woke the app for.
  public func waitForBackgroundEvents(limit: Duration) async {
    let deadline = ContinuousClock.now + limit
    while !delegate.takeEventsDelivered(), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
  }

  /// Takes over the uploads an earlier process handed to the system.
  private func adoptRunning() async {
    for task in await session.allTasks {
      delegate.adopt(task)
    }
  }

  private static func isInterruption(_ error: any Error) -> Bool {
    let error = error as NSError
    guard error.domain == NSURLErrorDomain else { return false }
    return [
      NSURLErrorCancelled, NSURLErrorBackgroundSessionWasDisconnected,
      NSURLErrorBackgroundSessionInUseByAnotherProcess,
    ].contains(error.code)
  }

  /// What a task's description holds, to tell its import in a later process.
  struct TransferID: Equatable, CustomStringConvertible {
    var importID: UUID
    var serverID: UUID

    init(importID: UUID, serverID: UUID) {
      self.importID = importID
      self.serverID = serverID
    }

    init?(_ description: String?) {
      let parts = (description ?? "").split(separator: "/").map { UUID(uuidString: String($0)) }
      guard parts.count == 2, let importID = parts[0], let serverID = parts[1] else { return nil }
      self.init(importID: importID, serverID: serverID)
    }

    var description: String { "\(importID.uuidString)/\(serverID.uuidString)" }
  }

  private struct Ended: Sendable {
    var data: Data
    var response: URLResponse?
    var error: (any Error)?
  }

  /// Keeps what is known of each transfer. A transfer that ends before
  /// anyone waits, as after a relaunch, is kept until someone does.
  private final class Delegate: NSObject, URLSessionDataDelegate, Sendable {
    typealias Continuation = CheckedContinuation<Ended, any Error>

    private struct Waiter {
      var id: UUID
      var progress: @Sendable (Int64, Int64) -> Void
      var continuation: Continuation
    }

    private struct Transfer {
      var task: URLSessionTask
      var data = Data()
      var ended: Ended?
      var waiter: Waiter?
    }

    private struct State {
      var transfers: [UUID: Transfer] = [:]
      /// Tasks that ended or were cancelled here. The session may still list
      /// or report them, and they must not be adopted again.
      var over: Set<Int> = []
      var eventsDelivered = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let identityName: @Sendable (UUID) -> String?

    init(identityName: @escaping @Sendable (UUID) -> String?) {
      self.identityName = identityName
    }

    var importIDs: Set<UUID> { state.withLock { Set($0.transfers.keys) } }

    func adopt(_ task: URLSessionTask) {
      guard let id = TransferID(task.taskDescription) else { return }
      state.withLockUnchecked { state in
        guard !state.over.contains(task.taskIdentifier),
          state.transfers[id.importID] == nil
        else { return }
        state.transfers[id.importID] = Transfer(task: task)
      }
    }

    func wait(
      for importID: UUID, waiter id: UUID, progress: @escaping @Sendable (Int64, Int64) -> Void,
      continuation: Continuation
    ) {
      // Before the wait is registered, so it cannot follow a later count.
      if let task = state.withLockUnchecked({ $0.transfers[importID]?.task }),
        task.countOfBytesSent > 0
      {
        progress(
          task.countOfBytesSent, max(task.countOfBytesSent, task.countOfBytesExpectedToSend))
      }
      let (result, replaced) = state.withLockUnchecked {
        state -> (Result<Ended, any Error>?, Waiter?) in
        guard let transfer = state.transfers[importID] else {
          return (.failure(ImportTransferInterrupted()), nil)
        }
        if let ended = transfer.ended {
          state.transfers[importID] = nil
          return (.success(ended), nil)
        }
        state.transfers[importID]?.waiter = Waiter(
          id: id, progress: progress, continuation: continuation)
        return (nil, transfer.waiter)
      }
      replaced?.continuation.resume(throwing: CancellationError())
      if let result { continuation.resume(with: result) }
    }

    func stopWaiting(for importID: UUID, waiter id: UUID) {
      let waiter = state.withLockUnchecked { state -> Waiter? in
        guard let waiter = state.transfers[importID]?.waiter, waiter.id == id else { return nil }
        state.transfers[importID]?.waiter = nil
        return waiter
      }
      waiter?.continuation.resume(throwing: CancellationError())
    }

    /// Forgets a transfer and ends the wait for it.
    func remove(_ importID: UUID) -> URLSessionTask? {
      let transfer = state.withLockUnchecked { state -> Transfer? in
        guard let transfer = state.transfers.removeValue(forKey: importID) else { return nil }
        state.over.insert(transfer.task.taskIdentifier)
        return transfer
      }
      transfer?.waiter?.continuation.resume(throwing: CancellationError())
      return transfer?.task
    }

    func takeEventsDelivered() -> Bool {
      state.withLock { state in
        defer { state.eventsDelivered = false }
        return state.eventsDelivered
      }
    }

    /// Changes the transfer of `task`, unless the import has a newer one or
    /// none any more.
    private func update<T>(
      _ task: URLSessionTask, _ change: (inout State, UUID) -> T?
    ) -> T? {
      guard let id = TransferID(task.taskDescription) else { return nil }
      return state.withLockUnchecked { state in
        guard
          state.transfers[id.importID]?.task.taskIdentifier == task.taskIdentifier
        else { return nil }
        return change(&state, id.importID)
      }
    }

    func urlSession(
      _: URLSession, task: URLSessionTask, didSendBodyData _: Int64, totalBytesSent: Int64,
      totalBytesExpectedToSend: Int64
    ) {
      let progress = update(task) { $0.transfers[$1]?.waiter?.progress }
      progress?(totalBytesSent, totalBytesExpectedToSend)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      // Its first event in this process, when it ended before the launch.
      adopt(dataTask)
      _ = update(dataTask) { $0.transfers[$1]?.data.append(data) }
    }

    func urlSession(
      _: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
      adopt(task)
      NetworkTransfer.record(
        bytes: Int(task.countOfBytesSent + task.countOfBytesReceived), category: .other)
      let delivery = update(task) { state, importID -> (Waiter, Ended)? in
        guard let transfer = state.transfers[importID] else { return nil }
        state.over.insert(task.taskIdentifier)
        let ended = Ended(data: transfer.data, response: task.response, error: error)
        guard let waiter = transfer.waiter else {
          state.transfers[importID]?.ended = ended
          return nil
        }
        state.transfers[importID] = nil
        return (waiter, ended)
      }
      if let (waiter, ended) = delivery {
        waiter.continuation.resume(returning: ended)
      }
    }

    func urlSession(
      _: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
      guard
        challenge.protectionSpace.authenticationMethod
          == NSURLAuthenticationMethodClientCertificate,
        let id = TransferID(task.taskDescription),
        let name = identityName(id.serverID),
        let identity = Keychain.readIdentity(name: name)
      else { return (.performDefaultHandling, nil) }
      return (.useCredential, PaperlessURLSessionDelegate.credential(for: identity))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession _: URLSession) {
      state.withLock { $0.eventsDelivered = true }
    }
  }
}
