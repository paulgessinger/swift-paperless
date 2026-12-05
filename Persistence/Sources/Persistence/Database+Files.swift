import Common
import Foundation
import GRDB

/// A file found on disk without a row, to be entered into the index by the
/// repair walk. Carries what the legacy sidecar and the file system know.
public struct FileAdoption: Sendable, Equatable {
  public let key: ContentStore.Key
  public let size: Int64
  public let modified: Date?
  public let storedAt: Date
  public let lastAccessedAt: Date?

  public init(
    key: ContentStore.Key, size: Int64, modified: Date?, storedAt: Date, lastAccessedAt: Date?
  ) {
    self.key = key
    self.size = size
    self.modified = modified
    self.storedAt = storedAt
    self.lastAccessedAt = lastAccessedAt
  }
}

/// What the indexed files occupy, summed from `size`, split by kind: document
/// files (originals and archives), their OCR texts, and thumbnails.
public struct FileUsage: Sendable, Equatable {
  public var documents: DiskUsage
  public var documentsByServer: [UUID: DiskUsage]
  public var text: DiskUsage
  public var thumbnails: DiskUsage
  /// Every kind's bytes together.
  public var bytesByServer: [UUID: Int64]

  public init(
    documents: DiskUsage = .zero, documentsByServer: [UUID: DiskUsage] = [:],
    text: DiskUsage = .zero, thumbnails: DiskUsage = .zero, bytesByServer: [UUID: Int64] = [:]
  ) {
    self.documents = documents
    self.documentsByServer = documentsByServer
    self.text = text
    self.thumbnails = thumbnails
    self.bytesByServer = bytesByServer
  }
}

/// The file index (`file`): the rows behind the `ContentStore`'s blobs.
///
/// Async only, like every cache table — see the rule in `Database+Connections`.
extension Database {
  /// The row for `key` if its file was fetched against exactly `modified`.
  public func freshFile(_ key: ContentStore.Key, modified: Date) async throws -> FileRecord? {
    try await wrappingAsync("freshFile") {
      try await writer.read { db in
        try Self.file(for: key)
          .filter(Column("modified") == modified.timeIntervalSinceReferenceDate)
          .fetchOne(db)
      }
    }
  }

  /// The row for `key`, whatever `modified` it was fetched against.
  public func storedFile(_ key: ContentStore.Key) async throws -> FileRecord? {
    try await wrappingAsync("storedFile") {
      try await writer.read { db in try Self.file(for: key).fetchOne(db) }
    }
  }

  /// Insert or replace the row for `key`. A `nil` `lastAccessedAt` keeps the
  /// replaced row's: refreshing a file is not an access. Returns the bytes the evictable
  /// files of `key`'s pool take after the write, for the caller to hold
  /// against that pool's budget; `nil` for a file that is pinned, which adds
  /// nothing to them. The sum reads the whole pool, and a library fill stores
  /// thousands of pinned files.
  ///
  /// - Parameter text: the text stored at a `content` key, indexed with the
  ///   row (see `Database+TextIndex`).
  @discardableResult
  public func recordFile(
    _ key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?, checksum: String?,
    storedAt: Date, lastAccessedAt: Date?, text: String? = nil
  ) async throws -> Int64? {
    try await wrappingAsync("recordFile") {
      try await writer.write { db in
        var record = FileRecord(
          key, documentID: documentID, size: size, modified: modified, checksum: checksum,
          storedAt: storedAt, lastAccessedAt: lastAccessedAt)
        if lastAccessedAt == nil {
          record.lastAccessedAt = try Self.file(for: key).fetchOne(db)?.lastAccessedAt
        }
        try record.save(db)
        if key.kind == .content {
          if let text {
            try Self.indexText(db, key, checksum: checksum, text: text)
          } else {
            try Self.dropStaleText(db, key, checksum: checksum)
          }
        }
        let pool = EvictionPool(kind: key.kind)
        let isEvictable = try !FileRecord.evictable(pool)
          .filter(
            Column("server_id") == key.serverID && Column("version_id") == key.versionID
              && Column("kind") == key.kind.rawValue
          )
          .isEmpty(db)
        return isEvictable ? try Self.evictableBytes(db, pool: pool) : nil
      }
    }
  }

  /// Stamp `key` as accessed at `date`.
  public func touchFile(_ key: ContentStore.Key, at date: Date) async throws {
    try await wrappingAsync("touchFile") {
      try await writer.write { db in
        _ = try Self.file(for: key).updateAll(
          db, Column("last_accessed_at").set(to: date.timeIntervalSinceReferenceDate))
      }
    }
  }

  public func deleteFile(_ key: ContentStore.Key) async throws {
    try await wrappingAsync("deleteFile") {
      try await writer.write { db in
        _ = try Self.file(for: key).deleteAll(db)
      }
    }
  }

  /// Delete `rows` as they were read and return the ones that were still
  /// there: a row re-written since, with a newer `stored_at`, describes a new
  /// file and is left alone. The caller unlinks only what it claimed here.
  @discardableResult
  public func deleteFiles(_ rows: [FileRecord]) async throws -> [FileRecord] {
    try await wrappingAsync("deleteFiles") {
      try await writer.write { db in
        var claimed: [FileRecord] = []
        for row in rows {
          let deleted = try Self.file(
            serverID: row.serverId, versionID: row.versionId, kind: row.kind
          )
          .filter(Column("stored_at") == row.storedAt)
          .deleteAll(db)
          if deleted > 0 {
            claimed.append(row)
          }
        }
        return claimed
      }
    }
  }

  /// Bytes the evictable files of `pool` take.
  public func evictableFileBytes(pool: EvictionPool = .documents) async throws -> Int64 {
    try await wrappingAsync("evictableFileBytes") {
      try await writer.read { db in try Self.evictableBytes(db, pool: pool) }
    }
  }

  /// Rows whose version no cached document is at any more: superseded
  /// versions, documents the cache dropped, and servers that are gone. The
  /// same rule as ``retainedContentVersions()``, applied in one query.
  public func unreferencedFiles() async throws -> [FileRecord] {
    try await wrappingAsync("unreferencedFiles") {
      try await writer.read { db in
        let file = TableAlias()
        let atThisVersion =
          DocumentRecord
          .filter(Column("server_id") == file[Column("server_id")])
          .filter(Self.currentVersionID == file[Column("version_id")])
        return try FileRecord.aliased(file).filter(!atThisVersion.exists()).fetchAll(db)
      }
    }
  }

  /// The evictable rows of `pool` to remove, never accessed ones first and then
  /// the least recently accessed, so that what remains fits `budget`. Never the most recently accessed
  /// row, so a single file larger than the budget stays; and never one
  /// accessed after `protectAccessedAfter`, which stops the walk since later
  /// rows are newer.
  public func evictionCandidates(
    budget: Int64, protectAccessedAfter cutoff: Date, pool: EvictionPool = .documents
  ) async throws -> [FileRecord] {
    try await wrappingAsync("evictionCandidates") {
      try await writer.read { db in
        var total = try Self.evictableBytes(db, pool: pool)
        guard total > budget else { return [] }
        var rows = try FileRecord.evictable(pool)
          .order(Column("last_accessed_at").asc, Column("stored_at").asc)
          .fetchAll(db)
        rows.removeLast()
        var candidates: [FileRecord] = []
        for row in rows where total > budget {
          if let accessed = row.lastAccessedAt, accessed >= cutoff.timeIntervalSinceReferenceDate {
            break
          }
          candidates.append(row)
          total -= row.size
        }
        return candidates
      }
    }
  }

  /// Delete and return the server's evictable rows that were never accessed:
  /// what a sync fetched and nobody opened. The caller unlinks their files. In
  /// one transaction, so a document opened or kept meanwhile isn't claimed.
  public func claimUnopenedFiles(serverID: UUID) async throws -> [FileRecord] {
    try await wrappingAsync("claimUnopenedFiles") {
      try await writer.write { db in
        let rows = try EvictionPool.allCases.flatMap { pool in
          try FileRecord.evictable(pool)
            .filter(Column("server_id") == serverID && Column("last_accessed_at") == nil)
            .fetchAll(db)
        }
        for row in rows {
          try Self.file(serverID: row.serverId, versionID: row.versionId, kind: row.kind)
            .deleteAll(db)
        }
        return rows
      }
    }
  }

  /// Every row of the server, or of all servers.
  public func files(serverID: UUID?) async throws -> [FileRecord] {
    try await wrappingAsync("files") {
      try await writer.read { db in
        guard let serverID else { return try FileRecord.fetchAll(db) }
        return try FileRecord.filter(Column("server_id") == serverID).fetchAll(db)
      }
    }
  }

  /// Every row the index holds.
  public func allFiles() async throws -> [FileRecord] {
    try await wrappingAsync("allFiles") {
      try await writer.read { db in try FileRecord.fetchAll(db) }
    }
  }

  /// Every key the index holds.
  public func allFileKeys() async throws -> Set<ContentStore.Key> {
    Set(try await allFiles().compactMap(\.key))
  }

  /// Enter files found on disk into the index, resolving each one's document
  /// from the version it is filed under. Returns the keys of the files no
  /// cached document is at, which the caller removes.
  public func adoptFiles(_ candidates: [FileAdoption]) async throws -> [ContentStore.Key] {
    try await wrappingAsync("adoptFiles") {
      try await writer.write { db in
        var unresolved: [ContentStore.Key] = []
        for candidate in candidates {
          // The document whose current version the file is filed under.
          let documentID =
            try DocumentRecord
            .select(Column("id"), as: UInt.self)
            .filter(Column("server_id") == candidate.key.serverID)
            .filter(Self.currentVersionID == candidate.key.versionID)
            .fetchOne(db)
          guard let documentID else {
            unresolved.append(candidate.key)
            continue
          }
          try FileRecord(
            candidate.key, documentID: documentID, size: candidate.size,
            modified: candidate.modified, checksum: nil, storedAt: candidate.storedAt,
            lastAccessedAt: candidate.lastAccessedAt
          ).save(db)
        }
        return unresolved
      }
    }
  }

  /// Emits now, and again whenever the index's file count or total size
  /// changes: a download, a thumbnail, an eviction. Access stamps don't count.
  /// Only the newest change is buffered, so a slow consumer sees one pending
  /// change rather than a backlog.
  public func observeFileIndexChanges() -> AsyncThrowingStream<Void, Error> {
    let observation =
      ValueObservation
      .tracking { db -> [Double] in
        guard let row = try Row.fetchOne(db, sql: "SELECT count(*), total(size) FROM file")
        else { return [] }
        let count: Int64 = row[0]
        let size: Double = row[1]
        return [Double(count), size]
      }
      .removeDuplicates()
    let writer = writer
    return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
      let task = Task {
        do {
          for try await _ in observation.values(in: writer) {
            continuation.yield()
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

  /// What the indexed files occupy, from `size`; no directory walk.
  public func fileUsage() async throws -> FileUsage {
    try await wrappingAsync("fileUsage") {
      try await writer.read { db in
        var usage = FileUsage()
        for row in try Self.fileUsageByServerAndKind(db) {
          usage.bytesByServer[row.serverID, default: 0] += row.usage.bytes
          switch ContentStore.Kind(rawValue: row.kind) {
          case .thumbnail:
            usage.thumbnails += row.usage
          case .content:
            usage.text += row.usage
          case .original, .archive, nil:
            usage.documents += row.usage
            usage.documentsByServer[row.serverID, default: .zero] += row.usage
          }
        }
        return usage
      }
    }
  }

  // MARK: - Query bodies

  /// The version a `document` row's files are filed under: its current version,
  /// or the document id for a row without versions (the column's `NOT NULL
  /// DEFAULT 0` reads as "none"; the document id is the root version's id).
  static let currentVersionID = SQL("COALESCE(NULLIF(current_version_id, 0), id)").sqlExpression

  static func file(serverID: UUID, versionID: UInt, kind: String)
    -> QueryInterfaceRequest<FileRecord>
  {
    FileRecord.filter(
      Column("server_id") == serverID && Column("version_id") == versionID
        && Column("kind") == kind)
  }

  private static func file(for key: ContentStore.Key) -> QueryInterfaceRequest<FileRecord> {
    file(serverID: key.serverID, versionID: key.versionID, kind: key.kind.rawValue)
  }

  static func evictableBytes(_ db: GRDB.Database, pool: EvictionPool = .documents) throws -> Int64 {
    try FileRecord.evictable(pool)
      .select(sum(Column("size")) ?? 0, as: Int64.self)
      .fetchOne(db) ?? 0
  }

  /// Count and bytes per server and kind, ordered by kind, for the usage sums
  /// and the statistics.
  static func fileUsageByServerAndKind(_ db: GRDB.Database) throws
    -> [(serverID: UUID, kind: String, usage: DiskUsage)]
  {
    let request =
      FileRecord
      .select(
        Column("server_id"), Column("kind"), count(Column("kind")).forKey("n"),
        (sum(Column("size")) ?? 0).forKey("bytes")
      )
      .group(Column("server_id"), Column("kind"))
      .order(Column("kind"))
    return try Row.fetchAll(db, request).map {
      (
        serverID: $0["server_id"], kind: $0["kind"],
        usage: DiskUsage(bytes: $0["bytes"], files: $0["n"])
      )
    }
  }
}

extension FileRecord {
  /// A row for `key`, with the dates as the table stores them.
  init(
    _ key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?, checksum: String?,
    storedAt: Date, lastAccessedAt: Date?
  ) {
    self.init(
      serverId: key.serverID, versionId: key.versionID, kind: key.kind.rawValue,
      documentId: documentID, size: size, modified: modified?.timeIntervalSinceReferenceDate,
      checksum: checksum, storedAt: storedAt.timeIntervalSinceReferenceDate,
      lastAccessedAt: lastAccessedAt?.timeIntervalSinceReferenceDate)
  }
}
