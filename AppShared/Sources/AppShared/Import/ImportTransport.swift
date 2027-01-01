import DataModel
import Foundation
import Networking

/// The server calls the import queue makes, narrow enough to stub.
public protocol ImportTransport: Sendable {
  /// Uploads the file and returns the id of the task that consumes it, or
  /// `nil` from a server that does not name it. `progress` reports body bytes
  /// sent and the body's length.
  func upload(
    document: ProtoDocument, file: URL, filename: String,
    progress: @escaping @Sendable (_ sent: Int64, _ total: Int64) -> Void
  ) async throws -> UUID?

  /// The document whose original file has `checksum`, if any.
  func documentID(checksum: String) async throws -> UInt?

  /// The server's recent file tasks.
  func recentTasks() async throws -> [PaperlessTask]

  /// The task with the given id, or `nil` if the server knows none.
  func task(uuid: UUID) async throws -> PaperlessTask?
}

public enum ImportTransportError: Error, Equatable {
  /// No server with this id is configured.
  case unknownServer(UUID)
}

/// ``ImportTransport`` over a server's repository stack.
public struct RepositoryImportTransport: ImportTransport {
  /// How many unacknowledged tasks ``recentTasks()`` asks for.
  static let recentTaskLimit: UInt = 100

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
