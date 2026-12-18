import Foundation
import GRDB

/// Per-server sync-cursor operations (`server_sync_state`). The delta watermark,
/// the proactive-fill coverage timestamp, the attribute-comparison timestamp
/// and the freshness stamps are
/// regenerable state, written by `CachingRepository` and `ServerSession` and
/// reset by `clearCache`. Dates cross the boundary as
/// `Date?`; the on-disk shape (REAL `timeIntervalSinceReferenceDate`) stays
/// inside `Persistence`.
///
/// Async only, like every cache table — see the rule in `Database+Connections`.
extension Database {
  /// The newest document `modified` the changed-metadata delta has applied for
  /// this server, or `nil` if it has never baselined.
  public func deltaWatermark(serverID: UUID) async throws -> Date? {
    try await wrappingAsync("deltaWatermark") {
      try await writer.read { try Self.date(\.deltaWatermark, serverID: serverID, $0) }
    }
  }

  public func setDeltaWatermark(_ date: Date?, serverID: UUID) async throws {
    try await wrappingAsync("setDeltaWatermark") {
      try await writer.write {
        try Self.updateSyncState($0, serverID: serverID) {
          $0.deltaWatermark = date?.timeIntervalSinceReferenceDate
        }
      }
    }
  }

  /// When this server's library was last fully filled, or `nil` if never.
  public func libraryCoverageAt(serverID: UUID) async throws -> Date? {
    try await wrappingAsync("libraryCoverageAt") {
      try await writer.read { try Self.date(\.libraryCoverageAt, serverID: serverID, $0) }
    }
  }

  public func setLibraryCoverageAt(_ date: Date?, serverID: UUID) async throws {
    try await wrappingAsync("setLibraryCoverageAt") {
      try await writer.write {
        try Self.updateSyncState($0, serverID: serverID) {
          $0.libraryCoverageAt = date?.timeIntervalSinceReferenceDate
        }
      }
    }
  }

  /// Observe this server's `library_coverage_at`, emitting the current value
  /// immediately and again on every write (including a `clearCache` reset to
  /// `nil`). Backed by GRDB `ValueObservation`; consumers don't see GRDB types.
  public func observeLibraryCoverageAt(serverID: UUID) -> AsyncThrowingStream<Date?, Error> {
    observeDate(\.libraryCoverageAt, serverID: serverID)
  }

  /// When the reconcile last refreshed something for this server, or `nil` if
  /// never (or since the cache was cleared).
  public func setLastRefreshedAt(_ date: Date?, serverID: UUID) async throws {
    try await wrappingAsync("setLastRefreshedAt") {
      try await writer.write {
        try Self.updateSyncState($0, serverID: serverID) {
          $0.lastRefreshedAt = date?.timeIntervalSinceReferenceDate
        }
      }
    }
  }

  /// Observe this server's `last_refreshed_at`, like
  /// ``observeLibraryCoverageAt(serverID:)``.
  public func observeLastRefreshedAt(serverID: UUID) -> AsyncThrowingStream<Date?, Error> {
    observeDate(\.lastRefreshedAt, serverID: serverID)
  }

  /// Every server's `last_refreshed_at`, for the scheduler. Servers that have
  /// never refreshed are absent.
  public func lastRefreshes() async throws -> [UUID: Date] {
    try await wrappingAsync("lastRefreshes") {
      try await writer.read { db in
        var result: [UUID: Date] = [:]
        for record in try ServerSyncStateRecord.fetchAll(db) {
          if let stamp = record.lastRefreshedAt {
            result[record.serverId] = Date(timeIntervalSinceReferenceDate: stamp)
          }
        }
        return result
      }
    }
  }

  /// When the last completed comparison of the cached documents with the
  /// server's attributes started. `nil` if there was none, or since the cache
  /// was cleared or `replaceElements` found an element gone that a cached
  /// document refers to.
  public func attributesComparedAt(serverID: UUID) async throws -> Date? {
    try await wrappingAsync("attributesComparedAt") {
      try await writer.read { try Self.date(\.attributesComparedAt, serverID: serverID, $0) }
    }
  }

  public func setAttributesComparedAt(_ date: Date?, serverID: UUID) async throws {
    try await wrappingAsync("setAttributesComparedAt") {
      try await writer.write {
        try Self.updateSyncState($0, serverID: serverID) {
          $0.attributesComparedAt = date?.timeIntervalSinceReferenceDate
        }
      }
    }
  }

  // MARK: - Helpers

  private func observeDate(
    _ keyPath: KeyPath<ServerSyncStateRecord, Double?> & Sendable, serverID: UUID
  ) -> AsyncThrowingStream<Date?, Error> {
    let observation = ValueObservation.tracking { db in
      try ServerSyncStateRecord.fetchOne(db, key: serverID)?[keyPath: keyPath]
    }
    let writer = writer
    return AsyncThrowingStream { continuation in
      let task = Task {
        do {
          for try await stamp in observation.values(in: writer) {
            continuation.yield(stamp.map { Date(timeIntervalSinceReferenceDate: $0) })
          }
          continuation.finish()
        } catch is CancellationError {
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private static func date(
    _ keyPath: KeyPath<ServerSyncStateRecord, Double?>, serverID: UUID, _ db: GRDB.Database
  ) throws -> Date? {
    guard let stamp = try ServerSyncStateRecord.fetchOne(db, key: serverID)?[keyPath: keyPath]
    else { return nil }
    return Date(timeIntervalSinceReferenceDate: stamp)
  }

  /// Read-modify-write upsert preserving the row's other columns. Takes the
  /// caller's transaction so the change commits atomically with the rest of
  /// its work.
  static func updateSyncState(
    _ db: GRDB.Database, serverID: UUID, _ mutate: (inout ServerSyncStateRecord) -> Void
  ) throws {
    var record =
      try ServerSyncStateRecord.fetchOne(db, key: serverID)
      ?? ServerSyncStateRecord(serverId: serverID)
    mutate(&record)
    try record.upsert(db)
  }
}
