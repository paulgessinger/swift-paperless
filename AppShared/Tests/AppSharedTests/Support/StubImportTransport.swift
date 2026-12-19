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

/// A clock a test moves by hand.
final class TestClock: Sendable {
  private let date = OSAllocatedUnfairLock(
    initialState: Date(timeIntervalSinceReferenceDate: 800_000_000))

  var now: Date { date.withLock { $0 } }

  func advance(_ seconds: TimeInterval) {
    date.withLock { $0 += seconds }
  }
}
