import Foundation
import Persistence
import os

/// The pending imports of every server: their rows and their files.
///
/// Every state change goes through ``ImportStateMachine`` inside one database
/// transaction, so two writers, the Share Extension and the app included,
/// cannot both take an import through the same step. What became of an upload
/// is only written while the import is still at that attempt.
public final class ImportStore: Sendable {
  public enum StoreError: Error, Equatable {
    /// The database is the in-memory fallback, which would lose the import
    /// with the process.
    case notPersistent
    case noFiles
  }

  public let database: Database
  public let files: ImportFileStore
  let now: @Sendable () -> Date
  private let allowsInMemoryDatabase: Bool

  /// - Parameter allowsInMemoryDatabase: for tests. Production refuses to
  ///   create imports in a database that does not outlive the process.
  public init(
    database: Database, files: ImportFileStore, allowsInMemoryDatabase: Bool = false,
    now: @escaping @Sendable () -> Date = { .now }
  ) {
    self.database = database
    self.files = files
    self.allowsInMemoryDatabase = allowsInMemoryDatabase
    self.now = now
  }

  // MARK: - Creating

  /// Copies the sources and creates one draft per element of `documents`,
  /// whose sources become that document's files in order. Several drafts
  /// share a batch.
  ///
  /// A draft's title is `metadata`'s, or the first file's name without its
  /// extension if that is empty. Either every draft is created or none.
  public func createDrafts(
    documents: [[ImportSource]], serverID: UUID, origin: PendingImportRecord.Origin,
    sourceApp: String? = nil, metadata: PendingImportMetadata = PendingImportMetadata()
  ) async throws -> [PendingImport] {
    guard allowsInMemoryDatabase || database.fileURL != nil else {
      throw StoreError.notPersistent
    }
    guard !documents.isEmpty, documents.allSatisfy({ !$0.isEmpty }) else {
      throw StoreError.noFiles
    }
    let batchID = documents.count > 1 ? UUID() : nil
    let createdAt = now()
    var drafts: [PendingImport] = []
    do {
      for (index, sources) in documents.enumerated() {
        var record = PendingImportRecord(
          serverId: serverID, origin: origin, sourceApp: sourceApp, batchId: batchID,
          batchPosition: index, metadata: metadata, createdAt: createdAt)
        let fileRecords = try files.ingest(sources, importID: record.id)
        if record.metadata.title.isEmpty, let first = fileRecords.first {
          record.metadata.title = (first.originalFilename as NSString).deletingPathExtension
        }
        drafts.append(PendingImport(record: record, files: fileRecords))
      }
      try await database.replacePendingImports(inserting: drafts)
    } catch {
      for draft in drafts {
        files.remove(importID: draft.id)
      }
      throw error
    }
    for draft in drafts {
      files.finishIngest(importID: draft.id)
    }
    return drafts
  }

  // MARK: - Editing

  /// Throws unless `record` is a draft of `serverID`. Another process may have
  /// moved it since it was read, and its metadata names the server's elements.
  static func checkDraft(
    _ record: PendingImportRecord, of serverID: UUID
  ) throws(ImportTransitionError) {
    guard record.state == .draft else { throw .notADraft(record.state) }
    guard record.serverId == serverID else { throw .movedToOtherServer }
  }

  /// Changes a draft's metadata. Throws ``ImportTransitionError`` if it is not
  /// a draft, or not of `serverID`.
  @discardableResult
  public func updateMetadata(
    id: UUID, of serverID: UUID, _ body: @escaping @Sendable (inout PendingImportMetadata) -> Void
  ) async throws -> PendingImportRecord {
    let now = now()
    return try await database.updatePendingImport(id: id) { record in
      try Self.checkDraft(record, of: serverID)
      body(&record.metadata)
      record.updatedAt = now
    }
  }

  // MARK: - Transitions

  /// Takes the imports through `transition`, all or none. Throws
  /// ``ImportTransitionError/illegal(transition:from:)`` if one of them is in
  /// a state it does not apply to, and
  /// ``PendingImportError/notFound(_:)`` if one is gone.
  ///
  /// - Parameter attempt: the ``PendingImportRecord/attemptCount`` the
  ///   transition is about, if it is about one. Throws
  ///   ``ImportTransitionError/otherAttempt`` if the import has another.
  @discardableResult
  public func apply(
    _ transition: ImportTransition, to ids: [UUID], attempt: Int? = nil
  ) async throws -> [PendingImportRecord] {
    let now = now()
    let records = try await database.updatePendingImports(ids: ids) { record in
      guard attempt == nil || attempt == record.attemptCount else {
        throw ImportTransitionError.otherAttempt
      }
      try ImportStateMachine.apply(transition, to: &record, now: now)
    }
    // The server has the document now. The rows stay as the record of what
    // was sent; the copies are no longer the only ones.
    for record in records where record.state == .consumed {
      files.remove(importID: record.id)
    }
    return records
  }

  /// ``apply(_:to:attempt:)`` for one import.
  @discardableResult
  public func apply(
    _ transition: ImportTransition, to id: UUID, attempt: Int? = nil
  ) async throws -> PendingImportRecord {
    try await apply(transition, to: [id], attempt: attempt)[0]
  }

  /// Takes a queued import to send it, through
  /// ``ImportTransition/beginUpload(filename:)``. Throws
  /// ``PendingImportError/serverBusy`` while any process sends another import
  /// of its server, which is for as long as that one's last heartbeat is less
  /// than `staleAfter` from now. One from further in the future is from before
  /// the clock was set back, and does not count.
  @discardableResult
  public func beginUpload(
    _ id: UUID, filename: String, staleAfter: TimeInterval
  ) async throws -> PendingImportRecord {
    let now = now()
    return try await database.claimPendingImport(
      id: id,
      unlessBusyIn: now.addingTimeInterval(-staleAfter)...now.addingTimeInterval(staleAfter)
    ) { record in
      try ImportStateMachine.apply(.beginUpload(filename: filename), to: &record, now: now)
    }
  }

  /// Saves drafts of `serverID` for upload, all or none.
  public func enqueue(_ ids: [UUID], of serverID: UUID) async throws {
    let now = now()
    try await database.updatePendingImports(ids: ids) { record in
      try Self.checkDraft(record, of: serverID)
      try ImportStateMachine.apply(.enqueue, to: &record, now: now)
    }
  }

  /// Queues a failed or rejected import again.
  public func retry(_ id: UUID) async throws {
    try await apply(.retry, to: id)
  }

  /// Takes a queued, failed or rejected import back to a draft.
  public func edit(_ id: UUID) async throws {
    try await apply(.edit, to: id)
  }

  /// Deletes those of `ids` that are in one of `states`, with their files, and
  /// leaves the others: an import the server took meanwhile is not lost to a
  /// decision made before.
  /// - Returns: the discarded ids.
  @discardableResult
  public func discard(
    _ ids: [UUID], in states: Set<PendingImportRecord.State>
  ) async throws -> [UUID] {
    let discarded = try await database.deletePendingImports(ids: ids, inStates: states)
    for id in discarded {
      files.remove(importID: id)
    }
    return discarded
  }

  // MARK: - Maintenance

  /// How long a consumed import stays as history.
  public static let historyRetention: TimeInterval = 30 * 24 * 3600

  /// Deletes the consumed imports that finished longer ago than
  /// ``historyRetention``, or all of them if the user keeps no data on the
  /// device.
  @discardableResult
  public func pruneHistory() async throws -> [UUID] {
    let retention = database.keepsCacheInMemory ? 0 : Self.historyRetention
    let pruned = try await database.deleteConsumedPendingImports(
      finishedBefore: now().addingTimeInterval(-retention))
    for id in pruned {
      files.remove(importID: id)
    }
    return pruned
  }

  /// Removes the directories no import accounts for: what a removed server's
  /// imports left behind, and what a process that died mid-creation did.
  /// - Returns: the removed import ids.
  @discardableResult
  public func removeOrphanedFiles() async throws -> [UUID] {
    let database = database
    return try await files.removeOrphans(keeping: {
      Set(try await database.pendingImports().map(\.id))
    })
  }
}
