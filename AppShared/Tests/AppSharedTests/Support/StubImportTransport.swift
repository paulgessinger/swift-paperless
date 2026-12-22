import DataModel
import Foundation
import Networking
import os

@testable import AppShared

/// A scripted ``ImportTransport`` that records what it was asked.
final class StubImportTransport: ImportTransport, Sendable {
  struct Upload: Sendable, Equatable {
    var filename: String
    var title: String
    var bytes: Int
  }

  struct State: Sendable {
    var uploads: [Upload] = []
    /// What the next uploads do, first in, first out; an upload without a
    /// script is accepted under a fresh task id.
    var script: [Step] = []
    var documents: [String: UInt] = [:]
    var tasks: [PaperlessTask] = []
    var tasksByUUID: [UUID: PaperlessTask] = [:]
    var lookupError: RequestError?
    var requestError: RequestError?
    /// Whether uploads are left to an ``ImportUploadTransfers``.
    var makesRequests = false
    var lookups = 0
    var running = 0
    var maxRunning = 0
  }

  enum Step: Sendable {
    case accept(UUID?)
    /// Report `sent` body bytes, then throw.
    case fail(RequestError, sent: Int64)
    /// Suspend until cancelled.
    case hang
  }

  static let offline = RequestError.connectivity(
    code: .notConnectedToInternet, kind: .offline, detail: "offline")
  static let lost = RequestError.connectivity(
    code: .networkConnectionLost, kind: .connectionLost, detail: "lost")

  let state = OSAllocatedUnfairLock(initialState: State())

  var uploads: [Upload] { state.withLock { $0.uploads } }

  func script(_ steps: Step...) {
    state.withLock { $0.script.append(contentsOf: steps) }
  }

  func upload(
    document: ProtoDocument, file: URL, filename: String,
    progress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws -> UUID? {
    let size = Int64((try? Data(contentsOf: file).count) ?? 0)
    let step = state.withLock { state -> Step in
      state.uploads.append(
        Upload(filename: filename, title: document.title, bytes: Int(size)))
      state.running += 1
      state.maxRunning = max(state.maxRunning, state.running)
      return state.script.isEmpty ? .accept(UUID()) : state.script.removeFirst()
    }
    defer { state.withLock { $0.running -= 1 } }
    await Task.yield()
    switch step {
    case .accept(let task):
      progress(size / 2, size)
      progress(size, size)
      return task
    case .fail(let error, let sent):
      if sent > 0 { progress(sent, size) }
      throw error
    case .hang:
      progress(1, size)
      try await Task.sleep(for: .seconds(60))
      return nil
    }
  }

  func uploadRequest(
    document _: ProtoDocument, file: URL, filename: String, body: URL
  ) async throws -> URLRequest? {
    let (makesRequests, error) = state.withLock { ($0.makesRequests, $0.requestError) }
    guard makesRequests else { return nil }
    try Data(contentsOf: file).write(to: body)
    if let error { throw error }
    var request = URLRequest(url: URL(string: "https://paperless.example.com/")!)
    request.setValue(filename, forHTTPHeaderField: "X-Filename")
    return request
  }

  func documentID(checksum: String) async throws -> UInt? {
    try state.withLock { state in
      state.lookups += 1
      if let error = state.lookupError { throw error }
      return state.documents[checksum]
    }
  }

  func recentTasks() async throws -> [PaperlessTask] {
    try state.withLock { state in
      if let error = state.lookupError { throw error }
      return state.tasks
    }
  }

  func task(uuid: UUID) async throws -> PaperlessTask? {
    try state.withLock { state in
      state.lookups += 1
      if let error = state.lookupError { throw error }
      return state.tasksByUUID[uuid]
    }
  }
}

/// Transfers a test ends by hand. Shared by two engines, it is the system's
/// part of two processes that follow each other.
actor StubImportTransfers: ImportUploadTransfers {
  private struct Waiter {
    var progress: @Sendable (Int64, Int64) -> Void
    var continuation: CheckedContinuation<UUID?, any Error>
  }

  private(set) var started: [UUID] = []
  private(set) var cancelled: [UUID] = []
  private(set) var bodyExisted = true
  private var running: [UUID: Int64] = [:]
  private var ended: [UUID: Result<UUID?, any Error>] = [:]
  private var waiters: [UUID: Waiter] = [:]

  var waiting: Set<UUID> { Set(waiters.keys) }

  func start(importID: UUID, serverID _: UUID, request _: URLRequest, body: URL) {
    started.append(importID)
    bodyExisted = bodyExisted && FileManager.default.fileExists(atPath: body.path)
    running[importID] = 0
  }

  /// A transfer an earlier process started, with `sent` of 100 bytes gone.
  func add(_ importID: UUID, sent: Int64) { running[importID] = sent }

  func importIDs() -> Set<UUID> { Set(running.keys).union(ended.keys) }

  func outcome(
    of importID: UUID, progress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws -> UUID? {
    if let result = ended.removeValue(forKey: importID) { return try result.get() }
    guard let sent = running[importID] else { throw ImportTransferInterrupted() }
    if sent > 0 { progress(sent, 100) }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        waiters[importID] = Waiter(progress: progress, continuation: $0)
        if Task.isCancelled { stopWaiting(importID) }
      }
    } onCancel: {
      Task { await self.stopWaiting(importID) }
    }
  }

  private func stopWaiting(_ importID: UUID) {
    waiters.removeValue(forKey: importID)?.continuation.resume(throwing: CancellationError())
  }

  func end(_ importID: UUID, _ result: Result<UUID?, any Error>) {
    running[importID] = nil
    if let waiter = waiters.removeValue(forKey: importID) {
      waiter.continuation.resume(with: result)
    } else {
      ended[importID] = result
    }
  }

  func cancel(importID: UUID) {
    cancelled.append(importID)
    running[importID] = nil
    ended[importID] = nil
    stopWaiting(importID)
  }
}

/// A clock a test moves by hand.
final class TestClock: Sendable {
  private let date = OSAllocatedUnfairLock(
    initialState: Date(timeIntervalSinceReferenceDate: 800_000_000))

  var now: Date { date.withLock { $0 } }

  func advance(_ seconds: TimeInterval) {
    date.withLock { $0 += seconds }
  }
}
