import Common
import DataModel
import Foundation
import GRDB

/// GRDB record for a row in the `file` table: one cached blob in the
/// `ContentStore`, keyed like the store.
///
/// `kind` is the raw `ContentStore.Kind`. Timestamps are
/// `timeIntervalSinceReferenceDate` (REAL).
public struct FileRecord:
  FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable, Equatable
{
  public static let databaseTableName = "file"

  public var serverId: UUID
  public var versionId: UInt
  public var kind: String
  public var documentId: UInt
  public var size: Int64
  public var modified: Double?
  public var checksum: String?
  public var storedAt: Double
  public var lastAccessedAt: Double?

  enum CodingKeys: String, CodingKey {
    case serverId = "server_id"
    case versionId = "version_id"
    case kind
    case documentId = "document_id"
    case size
    case modified
    case checksum
    case storedAt = "stored_at"
    case lastAccessedAt = "last_accessed_at"
  }

  /// The store key this row describes; `nil` for a kind this build doesn't know.
  public var key: ContentStore.Key? {
    ContentStore.Kind(rawValue: kind).map {
      ContentStore.Key(serverID: serverId, versionID: versionId, kind: $0)
    }
  }

  /// The kinds the file pass keeps on the device: a document's archive and
  /// its text, for a server whose mode keeps them or a document kept offline.
  static let pinnableKinds = [ContentStore.Kind.archive, .content].map(\.rawValue)

  /// The rows a storage budget may evict, least recently accessed first: the
  /// pool's kinds, except its pinned kinds for a server whose mode keeps them
  /// and for a document kept offline. The one definition of "evictable".
  static func evictable(_ pool: EvictionPool) -> QueryInterfaceRequest<FileRecord> {
    let file = TableAlias()
    let server = ConnectionRecord.filter(Column("id") == file[Column("server_id")])
    func keeps(_ keeps: (OfflineBrowsingMode) -> Bool) -> SQLExpression {
      let modes = OfflineBrowsingMode.allCases.filter(keeps).map(\.rawValue)
      return server.filter(modes.contains(ConnectionRecord.Columns.offlineBrowsingMode)).exists()
    }
    let isContent = Column("kind") == ContentStore.Kind.content.rawValue
    let keptByMode =
      (isContent && keeps(\.keepsLibraryContents))
      || (!isContent && keeps(\.keepsLibraryFiles))
    let kept = KeptOfflineRecord.keeping(
      server: file[Column("server_id")], document: file[Column("document_id")])
    return aliased(file)
      .filter(pool.kinds.contains(Column("kind")))
      .filter(
        !(pool.pinnedKinds.contains(Column("kind"))
          && (keptByMode || kept.exists())))
  }
}

/// A set of file kinds held against one storage budget.
public enum EvictionPool: Sendable, CaseIterable {
  /// Originals, archives and texts, against `StoragePolicy.documentBudgetBytes`.
  case documents
  /// Thumbnails, against `StoragePolicy.thumbnailBudgetBytes`.
  case thumbnails

  /// The pool a file of `kind` is held in.
  public init(kind: ContentStore.Kind) {
    switch kind {
    case .original, .archive, .content: self = .documents
    case .thumbnail: self = .thumbnails
    }
  }

  var kinds: [String] {
    switch self {
    case .documents: [ContentStore.Kind.original, .archive, .content].map(\.rawValue)
    case .thumbnails: [ContentStore.Kind.thumbnail.rawValue]
    }
  }

  /// The kinds that are exempt for a kept document, and for a server whose
  /// mode keeps them.
  var pinnedKinds: [String] {
    switch self {
    case .documents: FileRecord.pinnableKinds
    case .thumbnails: [ContentStore.Kind.thumbnail.rawValue]
    }
  }
}
