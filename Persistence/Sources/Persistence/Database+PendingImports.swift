import Foundation
import GRDB

public enum PendingImportError: Error, Equatable {
  case notFound(UUID)
  /// The import is not in the state the write requires.
  case unexpectedState(UUID, PendingImportRecord.State)
  /// Another import of the same server is being uploaded.
  case serverBusy
}

/// The import queue's rows. Async only, like every table but `server`.
///
/// They are user data that exists only on this device, so they go through
/// ``Database/configuration``: in the file also when the cache is in memory.
///
/// The observations deliver this process's writes only. Rows another process
/// wrote (the Share Extension's drafts, the app's uploads) appear on the next
/// read.
extension Database {
  // MARK: - Reads

  public func pendingImport(id: UUID) async throws -> PendingImport? {
    try await wrappingAsync("pendingImport") {
      try await configuration.read { db in
        try Self.fetchPendingImports(db, PendingImportRecord.filter(key: id)).first
      }
    }
  }

  /// Pending imports in the order they were created, optionally of one server
  /// and in the given states only.
  public func pendingImports(
    serverID: UUID? = nil, states: Set<PendingImportRecord.State>? = nil
  ) async throws -> [PendingImport] {
    try await wrappingAsync("pendingImports") {
      try await configuration.read { db in
        try Self.fetchPendingImports(db, Self.pendingImportRequest(serverID, states))
      }
    }
  }

  /// The queued import of a server that was saved first, of those in `ids` if
  /// given.
  public func nextQueuedPendingImport(
    serverID: UUID, among ids: Set<UUID>? = nil
  ) async throws -> PendingImport? {
    try await wrappingAsync("nextQueuedPendingImport") {
      try await configuration.read { db in
        var request =
          PendingImportRecord
          .filter(Column("server_id") == serverID)
          .filter(Column("state") == PendingImportRecord.State.queued.rawValue)
        if let ids {
          request = request.filter(keys: ids)
        }
        return try Self.fetchPendingImports(
          db, request.order(Column("queued_at"), Column.rowID).limit(1)
        ).first
      }
    }
  }

  /// How many imports per server hold files that exist only on this device
  /// (``PendingImportRecord/State/unsent``): what removing the server deletes.
  public func unsentPendingImportCounts() async throws -> [UUID: Int] {
    try await wrappingAsync("unsentPendingImportCounts") {
      try await configuration.read(Self.fetchUnsentPendingImportCounts)
    }
  }

  // MARK: - Writes

  /// Deletes and inserts imports in one transaction: creating drafts, and
  /// replacing some by others made of the same files. File rows of a deleted
  /// import go with it.
  ///
  /// With `requiring`, every import to delete must exist and be in that
  /// state; otherwise ``PendingImportError`` is thrown and nothing changes.
  public func replacePendingImports(
    deleting: [UUID] = [], inserting: [PendingImport],
    requiring state: PendingImportRecord.State? = nil
  ) async throws {
    try await wrappingAsync("replacePendingImports") {
      try await configuration.write { db -> Result<Void, any Error> in
        if let state {
          for id in deleting {
            guard let record = try PendingImportRecord.fetchOne(db, key: id) else {
              return .failure(PendingImportError.notFound(id))
            }
            guard record.state == state else {
              return .failure(PendingImportError.unexpectedState(id, record.state))
            }
          }
        }
        _ = try PendingImportRecord.deleteAll(db, keys: deleting)
        for pending in inserting {
          try pending.record.insert(db)
          for file in pending.files {
            try file.insert(db)
          }
        }
        return .success(())
      }
    }.get()
  }

  /// Reads the rows, applies `body` to each and writes them back, in one
  /// transaction. An error thrown by `body`, or a missing row
  /// (``PendingImportError/notFound(_:)``), is rethrown as is and leaves every
  /// row unchanged.
  ///
  /// The read and the write share a transaction, so a state check in `body`
  /// holds against other writers, another process included.
  @discardableResult
  public func updatePendingImports(
    ids: [UUID], _ body: @escaping @Sendable (inout PendingImportRecord) throws -> Void
  ) async throws -> [PendingImportRecord] {
    try await wrappingAsync("updatePendingImports") {
      try await configuration.write { db in try Self.updatePendingImports(db, ids: ids, body) }
    }.get()
  }

  /// ``updatePendingImports(ids:_:)`` for one row.
  @discardableResult
  public func updatePendingImport(
    id: UUID, _ body: @escaping @Sendable (inout PendingImportRecord) throws -> Void
  ) async throws -> PendingImportRecord {
    try await updatePendingImports(ids: [id], body)[0]
  }

  /// ``updatePendingImport(id:_:)``, unless another import of the same server is
  /// `uploading` with a heartbeat after `cutoff`: then
  /// ``PendingImportError/serverBusy`` is thrown. The check and the write share
  /// a transaction, so two processes cannot both pass it.
  @discardableResult
  public func claimPendingImport(
    id: UUID, busyAfter cutoff: Date,
    _ body: @escaping @Sendable (inout PendingImportRecord) throws -> Void
  ) async throws -> PendingImportRecord {
    try await wrappingAsync("claimPendingImport") {
      try await configuration.write { db -> Result<[PendingImportRecord], any Error> in
        guard let record = try PendingImportRecord.fetchOne(db, key: id) else {
          return .failure(PendingImportError.notFound(id))
        }
        let others =
          PendingImportRecord
          .filter(Column("server_id") == record.serverId)
          .filter(Column("state") == PendingImportRecord.State.uploading.rawValue)
          .filter(Column("heartbeat_at") > cutoff.timeIntervalSinceReferenceDate)
          .filter(Column("id") != id)
        guard try others.isEmpty(db) else { return .failure(PendingImportError.serverBusy) }
        return try Self.updatePendingImports(db, ids: [id], body)
      }
    }.get()[0]
  }

  /// Replaces an import's file rows, for a reorder or a removed page.
  public func setPendingImportFiles(
    _ files: [PendingImportFileRecord], importID: UUID
  ) async throws {
    try await wrappingAsync("setPendingImportFiles") {
      try await configuration.write { db in
        _ =
          try PendingImportFileRecord
          .filter(Column("import_id") == importID)
          .deleteAll(db)
        for file in files {
          try file.insert(db)
        }
      }
    }
  }

  /// Deletes the imports and, by cascade, their file rows. With `states`,
  /// only those in one of them.
  /// - Returns: the deleted ids.
  @discardableResult
  public func deletePendingImports(
    ids: [UUID], inStates states: Set<PendingImportRecord.State>? = nil
  ) async throws -> [UUID] {
    try await wrappingAsync("deletePendingImports") {
      try await configuration.write { db in
        var request = PendingImportRecord.filter(keys: ids)
        if let states {
          request = request.filter(states.map(\.rawValue).contains(Column("state")))
        }
        let existing = try UUID.fetchAll(db, request.select(Column("id")))
        _ = try PendingImportRecord.deleteAll(db, keys: existing)
        return existing
      }
    }
  }

  /// Deletes the consumed imports that finished before `date`.
  /// - Returns: the deleted ids.
  @discardableResult
  public func deleteConsumedPendingImports(finishedBefore date: Date) async throws -> [UUID] {
    try await wrappingAsync("deleteConsumedPendingImports") {
      try await configuration.write { db in
        let request =
          PendingImportRecord
          .filter(Column("state") == PendingImportRecord.State.consumed.rawValue)
          .filter(Column("finished_at") < date.timeIntervalSinceReferenceDate)
        let ids = try UUID.fetchAll(db, request.select(Column("id")))
        _ = try request.deleteAll(db)
        return ids
      }
    }
  }

  /// Stamps the consumed imports the user has not seen yet as seen.
  public func markConsumedPendingImportsSeen(at date: Date) async throws {
    try await wrappingAsync("markConsumedPendingImportsSeen") {
      try await configuration.write { db in
        _ =
          try PendingImportRecord
          .filter(Column("state") == PendingImportRecord.State.consumed.rawValue)
          .filter(Column("seen_at") == nil)
          .updateAll(db, Column("seen_at").set(to: date.timeIntervalSinceReferenceDate))
      }
    }
  }

  // MARK: - Observation

  /// Live list of every pending import with its files, in creation order.
  public func observePendingImports() -> AsyncThrowingStream<[PendingImport], Error> {
    stream(
      ValueObservation
        .tracking { db in try Self.fetchPendingImports(db, Self.pendingImportRequest(nil, nil)) }
        .removeDuplicates(),
      in: configuration)
  }

  /// Live ``unsentPendingImportCounts()``.
  public func observeUnsentPendingImportCounts() -> AsyncThrowingStream<[UUID: Int], Error> {
    stream(
      ValueObservation.tracking(Self.fetchUnsentPendingImportCounts).removeDuplicates(),
      in: configuration)
  }

  // MARK: - Query bodies

  private static func updatePendingImports(
    _ db: GRDB.Database, ids: [UUID], _ body: (inout PendingImportRecord) throws -> Void
  ) throws -> Result<[PendingImportRecord], any Error> {
    var updated: [PendingImportRecord] = []
    var failure: (any Error)?
    try db.inSavepoint {
      for id in ids {
        guard var record = try PendingImportRecord.fetchOne(db, key: id) else {
          failure = PendingImportError.notFound(id)
          return .rollback
        }
        do {
          try body(&record)
        } catch {
          failure = error
          return .rollback
        }
        try record.update(db)
        updated.append(record)
      }
      return .commit
    }
    return failure.map { .failure($0) } ?? .success(updated)
  }

  private static func pendingImportRequest(
    _ serverID: UUID?, _ states: Set<PendingImportRecord.State>?
  ) -> QueryInterfaceRequest<PendingImportRecord> {
    var request = PendingImportRecord.order(
      Column("created_at"), Column("batch_position"), Column.rowID)
    if let serverID {
      request = request.filter(Column("server_id") == serverID)
    }
    if let states {
      request = request.filter(states.map(\.rawValue).contains(Column("state")))
    }
    return request
  }

  private static func fetchPendingImports(
    _ db: GRDB.Database, _ request: QueryInterfaceRequest<PendingImportRecord>
  ) throws -> [PendingImport] {
    let records = try request.fetchAll(db)
    let files =
      try PendingImportFileRecord
      .filter(records.map(\.id).contains(Column("import_id")))
      .order(Column("position"))
      .fetchAll(db)
    let byImport = Dictionary(grouping: files, by: \.importId)
    return records.map { PendingImport(record: $0, files: byImport[$0.id] ?? []) }
  }

  private static func fetchUnsentPendingImportCounts(_ db: GRDB.Database) throws -> [UUID: Int] {
    let rows = try Row.fetchAll(
      db,
      PendingImportRecord
        .filter(PendingImportRecord.State.unsent.map(\.rawValue).contains(Column("state")))
        .select(Column("server_id"), count(Column("id")).forKey("count"))
        .group(Column("server_id")))
    return Dictionary(
      uniqueKeysWithValues: rows.map { ($0["server_id"] as UUID, $0["count"] as Int) })
  }
}
