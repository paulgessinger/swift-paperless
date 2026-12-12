import Common
import DataModel
import Foundation
import GRDB

/// One position in a cached query's ordered answer: either the full object (its
/// `document` row is cached) or a **skeleton** (the id is in `query_order` but the
/// object isn't cached yet — rendered as a placeholder). Row existence is the
/// only "loaded-ness" signal; there is no projection level.
public enum DocumentEntry: Sendable, Equatable, Identifiable {
  case loaded(Document)
  case skeleton(id: UInt)

  public var id: UInt {
    switch self {
    case .loaded(let document): document.id
    case .skeleton(let id): id
    }
  }

  /// The object if loaded, else `nil` (a skeleton).
  public var document: Document? {
    if case .loaded(let document) = self { document } else { nil }
  }
}

/// GRDB record for a cached `Document` (`document` table, keyed `(server_id, id)`).
///
/// Bespoke rather than an `ElementRecord`: documents are ordered through
/// `query_order` (never by `name`), and `Document` is not `Codable` — so the long
/// tail is an explicit storage `Payload`, mapped by hand (storage shape ≠ wire
/// shape ≠ domain shape).
///
/// There is no projection/completeness level: the list always requests
/// `full_perms`, so a stored row is always the complete object. "Loaded-ness" is
/// encoded by **row existence** — a `query_order` id with no `document` row is a
/// skeleton (rendered as a placeholder).
public struct DocumentRecord:
  FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable, Equatable
{
  public static let databaseTableName = "document"

  public var serverId: UUID
  public var id: UInt
  public var title: String
  public var asn: UInt?
  /// The document's notes count. A real column rather than a field of `payload`
  /// so the detail-fill predicate can be indexed SQL instead of `json_extract`
  /// over a `TEXT` blob (see `V9`) — and it lives *only* here, so there is no
  /// second copy in the blob to drift out of step.
  public var notesCount: Int
  /// `Document.currentVersionID`: the highest version id, falling back to the
  /// document id when there are no versions.
  ///
  /// Unlike `notesCount` this one *is* a denormalisation — `payload.versions`
  /// has to keep the full version objects, so this is an index over them, not
  /// their home. Kept in step by being written only in
  /// `init(serverId:domain:)`, alongside the payload it is derived from.
  public var currentVersionID: UInt
  /// A real column so a membership rewrite can place each row under it without
  /// parsing `data` (see `V12`). Lives only here, not in `payload`. Stored as
  /// reference-date seconds, the same value `query_order.placed_modified` holds.
  public var modified: Date?
  public var payload: Payload

  /// Storage-local copy of a `DocumentVersion` (decoupled from the domain type
  /// so the on-disk shape doesn't track domain changes).
  public struct VersionPayload: Codable, Sendable, Equatable {
    public var id: UInt
    public var added: Date
    public var label: String?
    public var checksum: String?
    public var isRoot: Bool
  }

  public struct Payload: Codable, Sendable, Equatable {
    public var documentType: UInt?
    public var correspondent: UInt?
    public var created: Date
    public var tags: [UInt]
    public var added: Date?
    public var originalFileName: String?
    public var archivedFileName: String?
    // Absent from rows cached before it was stored.
    public var mimeType: String?
    public var storagePath: UInt?
    public var owner: Owner
    public var pageCount: Int?
    public var customFields: CustomFieldRawEntryList
    public var versions: [VersionPayload]
    // Always populated — the list carries `full_perms`.
    public var permissions: Permissions?
  }

  enum CodingKeys: String, CodingKey {
    case serverId = "server_id"
    case id
    case title
    case asn
    case notesCount = "notes_count"
    case currentVersionID = "current_version_id"
    case modified
    case payload = "data"
  }

  /// Columns written from `payload` and never read back: `data` is what is
  /// decoded. See `encode(to:)`.
  private enum DerivedKeys: String, CodingKey {
    case correspondent
    case documentType = "document_type"
    case storagePath = "storage_path"
    case owner
    case created
    case added
    case pageCount = "page_count"
  }

  /// Invariant: the derived columns of a row equal the same attributes in its
  /// `data`. It holds because every insert and update of a row encodes the
  /// record here, which writes both from the one `payload`. A write limited to
  /// some columns (`update(_:columns:)`) skips them, so it must not be used to
  /// change `data`. The tags and custom fields have tables instead:
  /// `Database.replaceDocumentAttributeRows`.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(serverId, forKey: .serverId)
    try container.encode(id, forKey: .id)
    try container.encode(title, forKey: .title)
    try container.encodeIfPresent(asn, forKey: .asn)
    try container.encode(notesCount, forKey: .notesCount)
    try container.encode(currentVersionID, forKey: .currentVersionID)
    try container.encodeIfPresent(modified, forKey: .modified)
    try container.encode(payload, forKey: .payload)

    var derived = encoder.container(keyedBy: DerivedKeys.self)
    try derived.encodeIfPresent(payload.correspondent, forKey: .correspondent)
    try derived.encodeIfPresent(payload.documentType, forKey: .documentType)
    try derived.encodeIfPresent(payload.storagePath, forKey: .storagePath)
    // Encodes as the user's id, or NULL without an owner.
    try derived.encode(payload.owner, forKey: .owner)
    try derived.encode(payload.created, forKey: .created)
    try derived.encodeIfPresent(payload.added, forKey: .added)
    try derived.encodeIfPresent(payload.pageCount, forKey: .pageCount)
  }

  public static func databaseDateEncodingStrategy(for column: String)
    -> DatabaseDateEncodingStrategy
  {
    .timeIntervalSinceReferenceDate
  }

  public static func databaseDateDecodingStrategy(for column: String)
    -> DatabaseDateDecodingStrategy
  {
    .timeIntervalSinceReferenceDate
  }

  // Storage-dedicated JSON coders for the `data` column (sorted keys ⇒
  // deterministic on-disk output), matching the element records.
  public static func databaseJSONEncoder(for column: String) -> JSONEncoder {
    ElementStorage.encoder
  }

  public static func databaseJSONDecoder(for column: String) -> JSONDecoder {
    ElementStorage.decoder
  }
}

extension DocumentRecord {
  public init(serverId: UUID, domain: Document) {
    self.serverId = serverId
    id = domain.id
    title = domain.title
    asn = domain.asn
    notesCount = domain.notes.count
    currentVersionID = domain.currentVersionID
    modified = domain.modified
    payload = Payload(
      documentType: domain.documentType,
      correspondent: domain.correspondent,
      created: domain.created,
      tags: domain.tags,
      added: domain.added,
      originalFileName: domain.originalFileName,
      archivedFileName: domain.archivedFileName,
      mimeType: domain.mimeType,
      storagePath: domain.storagePath,
      owner: domain.owner,
      pageCount: domain.pageCount,
      customFields: domain.customFields,
      versions: domain.versions.map {
        VersionPayload(
          id: $0.id, added: $0.added, label: $0.label,
          checksum: $0.checksum, isRoot: $0.isRoot)
      },
      permissions: domain.permissions)
  }

  public var domain: Document {
    var document = Document(
      id: id,
      title: title,
      asn: asn,
      documentType: payload.documentType,
      correspondent: payload.correspondent,
      created: payload.created,
      tags: payload.tags,
      added: payload.added,
      modified: modified,
      originalFileName: payload.originalFileName,
      archivedFileName: payload.archivedFileName,
      mimeType: payload.mimeType,
      storagePath: payload.storagePath,
      owner: payload.owner,
      pageCount: payload.pageCount,
      notes: NotesPayload(count: notesCount),
      customFields: payload.customFields,
      versions: payload.versions.map {
        DocumentVersion(
          id: $0.id, added: $0.added, label: $0.label,
          checksum: $0.checksum, isRoot: $0.isRoot)
      })
    document.permissions = payload.permissions
    return document
  }
}
