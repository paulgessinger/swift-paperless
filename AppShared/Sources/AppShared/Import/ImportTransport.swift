import Common
import DataModel
import Foundation
import Networking
import os

/// The server calls the import queue makes, narrow enough to stub.
public protocol ImportTransport: Sendable {
  /// Uploads the file and returns the id of the task that consumes it, or
  /// `nil` from a server that does not name it. `progress` reports body bytes
  /// sent and the body's length.
  func upload(
    document: ProtoDocument, file: URL, filename: String,
    progress: @escaping @Sendable (_ sent: Int64, _ total: Int64) -> Void
  ) async throws -> UUID?

  /// The request of an upload, for a session that outlives the process, with
  /// its body written to `body`. `nil` where only ``upload(document:file:filename:progress:)``
  /// can send it.
  ///
  /// Throws if the server cannot be reached or wants a sign-in: a background
  /// session would wait for it without saying so.
  func uploadRequest(
    document: ProtoDocument, file: URL, filename: String, body: URL
  ) async throws -> URLRequest?

  /// The document whose original file has `checksum`, if any.
  func documentID(checksum: String) async throws -> UInt?

  /// The server's recent file tasks.
  func recentTasks() async throws -> [PaperlessTask]

  /// The task with the given id, or `nil` if the server knows none.
  func task(uuid: UUID) async throws -> PaperlessTask?
}

extension ImportTransport {
  /// The document made from `file`, whichever checksum the server uses.
  func documentID(of file: URL) async throws -> UInt? {
    for checksum in try ImportChecksum.candidates(of: file) {
      if let documentID = try await documentID(checksum: checksum) { return documentID }
    }
    return nil
  }
}

public enum ImportTransportError: Error, Equatable {
  /// No server with this id is configured.
  case unknownServer(UUID)
}

/// ``ImportTransport`` over a server's repository stack.
public struct RepositoryImportTransport: ImportTransport {
  /// How many unacknowledged tasks ``recentTasks()`` asks for.
  static let recentTaskLimit: UInt = 100

  /// The checksum of no document, for a cheap request that shows whether the
  /// server answers.
  static let probeChecksum = String(repeating: "0", count: 64)

  private let repository: any Repository

  public init(repository: any Repository) {
    self.repository = repository
  }

  public func upload(
    document: ProtoDocument, file: URL, filename: String,
    progress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws -> UUID? {
    try await repository.upload(
      document: document, file: file, filename: filename, progress: progress)
  }

  public func uploadRequest(
    document: ProtoDocument, file: URL, filename: String, body: URL
  ) async throws -> URLRequest? {
    do {
      _ = try await repository.documentID(checksum: Self.probeChecksum)
    } catch let error as RequestError where error.preventsUpload {
      throw error
    } catch {
      // The server answered. Whether it takes the upload is for the upload
      // to find out.
      Logger.shared.info("Probe before an upload failed: \(error)")
    }
    return try await repository.uploadRequest(
      document: document, file: file, filename: filename, body: body)
  }

  public func documentID(checksum: String) async throws -> UInt? {
    try await repository.documentID(checksum: checksum)
  }

  public func recentTasks() async throws -> [PaperlessTask] {
    try await repository.tasks(limit: Self.recentTaskLimit)
  }

  public func task(uuid: UUID) async throws -> PaperlessTask? {
    try await repository.task(uuid: uuid)
  }
}

extension RequestError {
  /// Whether the failure of one request means an upload would not get through
  /// either.
  fileprivate var preventsUpload: Bool {
    switch self {
    case .connectivity, .certificate, .localNetworkDenied, .unauthorized: true
    default: false
    }
  }
}
