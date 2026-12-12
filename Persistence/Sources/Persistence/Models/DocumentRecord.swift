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

  /// What a filter or sort reads, as columns (see `V24`). They live only here,
  /// not in `payload`. The tags and custom field values are rows of
  /// `document_tag` and `document_custom_field`, which
  /// ``Database/documents(_:from:)`` reads back.
  public var correspondent: UInt?
  public var documentType: UInt?
  public var storagePath: UInt?
  /// `nil` for a document without an owner.
  public var owner: UInt?
  /// Stored as the calendar day (``DocumentDay``).
  public var created: Date
  public var added: Date?
  public var pageCount: Int?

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
    public var originalFileName: String?
    public var archivedFileName: String?
    // Absent from rows cached before it was stored.
    public var mimeType: String?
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
    case correspondent = "correspondent_id"
    case documentType = "document_type_id"
    case storagePath = "storage_path_id"
    case owner = "owner_id"
    case created
    case added
    case pageCount = "page_count"
    case payload = "data"
  }

  public static func databaseDateEncodingStrategy(for column: String)
    -> DatabaseDateEncodingStrategy
  {
    guard column == "created" else { return .timeIntervalSinceReferenceDate }
    return .custom { date in DocumentDay.string(from: date) }
  }

  public static func databaseDateDecodingStrategy(for column: String)
    -> DatabaseDateDecodingStrategy
  {
    guard column == "created" else { return .timeIntervalSinceReferenceDate }
    return .custom { value in
      String.fromDatabaseValue(value).flatMap { DocumentDay.date(from: $0) }
    }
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
    correspondent = domain.correspondent
    documentType = domain.documentType
    storagePath = domain.storagePath
    owner = if case .user(let id) = domain.owner { id } else { nil }
    created = domain.created
    added = domain.added
    pageCount = domain.pageCount
    payload = Payload(
      originalFileName: domain.originalFileName,
      archivedFileName: domain.archivedFileName,
      mimeType: domain.mimeType,
      versions: domain.versions.map {
        VersionPayload(
          id: $0.id, added: $0.added, label: $0.label,
          checksum: $0.checksum, isRoot: $0.isRoot)
      },
      permissions: domain.permissions)
  }

  /// The document this row stands for, with its `document_tag` and
  /// `document_custom_field` rows.
  public func domain(tags: [UInt], customFields: CustomFieldRawEntryList) -> Document {
    var document = Document(
      id: id,
      title: title,
      asn: asn,
      documentType: documentType,
      correspondent: correspondent,
      created: created,
      tags: tags,
      added: added,
      modified: modified,
      originalFileName: payload.originalFileName,
      archivedFileName: payload.archivedFileName,
      mimeType: payload.mimeType,
      storagePath: storagePath,
      owner: owner.map { .user($0) } ?? .none,
      pageCount: pageCount,
      notes: NotesPayload(count: notesCount),
      customFields: customFields,
      versions: payload.versions.map {
        DocumentVersion(
          id: $0.id, added: $0.added, label: $0.label,
          checksum: $0.checksum, isRoot: $0.isRoot)
      })
    document.permissions = payload.permissions
    return document
  }
}

/// A document's `created` day as the `document.created` column holds it:
/// `YYYY-MM-DD`.
///
/// In memory the day is the instant of its midnight in the device's time zone,
/// as the API layer parses it. Stored as an instant, a row would name another
/// day once the device changes time zone; stored as the day it does not.
public enum DocumentDay {
  public static func string(from date: Date, calendar: Calendar = .current) -> String {
    let day = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
  }

  public static func date(from string: String, calendar: Calendar = .current) -> Date? {
    let parts = string.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
  }
}
