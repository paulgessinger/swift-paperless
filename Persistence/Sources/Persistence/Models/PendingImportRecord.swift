import DataModel
import Foundation
import GRDB

/// GRDB record for a row in the `pending_import` table: one document to create
/// on a server, from the copied files until the server has consumed it.
public struct PendingImportRecord:
  FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable, Equatable, Identifiable
{
  public static let databaseTableName = "pending_import"

  public enum State: String, Codable, Sendable, CaseIterable {
    /// Being edited; not sent.
    case draft
    /// Saved; waits for its turn, for the network, or for a sign-in.
    case queued
    /// A process is sending it, or was when it died.
    case uploading
    /// The server took the upload and is processing it.
    case accepted
    /// The server created the document.
    case consumed
    /// The upload did not go through and waits for the user.
    case failed
    /// The server's task did not create a document.
    case rejected

    /// The states in which the files exist only on this device, so deleting
    /// the row loses them.
    public static let unsent: Set<State> = [.draft, .queued, .uploading, .failed, .rejected]
  }

  public enum Origin: String, Codable, Sendable {
    case app
    case shareExtension = "share_extension"
    case intent
    case scanner
  }

  public enum ErrorKind: String, Codable, Sendable {
    /// The device was offline or the server could not be reached.
    case connectivity
    /// The server answered 401; the import waits for a sign-in.
    case unauthorized
    /// The server answered with another error status, in `errorStatus`.
    case http
    /// The body was sent, or may have been, and no answer arrived.
    case unknownOutcome
    /// The upload could not be prepared from the stored files.
    case preparation
    /// The server's task failed.
    case processing
    /// The server's task rejected the file as a duplicate of `duplicateOf`.
    case duplicate
  }

  public var id: UUID
  public var serverId: UUID
  public var state: State
  public var origin: Origin
  public var sourceApp: String?
  public var batchId: UUID?
  public var batchPosition: Int
  public var metadata: PendingImportMetadata
  public var createdAt: Date
  public var updatedAt: Date
  public var queuedAt: Date?
  public var uploadStartedAt: Date?
  public var heartbeatAt: Date?
  public var acceptedAt: Date?
  public var finishedAt: Date?
  public var seenAt: Date?
  public var attemptCount: Int
  public var uploadFilename: String?
  /// Whether the last upload sent the smaller copies of the images.
  public var uploadReduced: Bool?
  public var taskUuid: UUID?
  /// The document the server created.
  public var documentId: UInt?
  /// The existing document this one duplicates, on a rejected duplicate or on
  /// one the server consumed with a warning.
  public var duplicateOf: UInt?
  public var errorKind: ErrorKind?
  public var errorMessage: String?
  public var errorStatus: Int?

  public init(
    id: UUID = UUID(), serverId: UUID, state: State = .draft, origin: Origin,
    sourceApp: String? = nil, batchId: UUID? = nil, batchPosition: Int = 0,
    metadata: PendingImportMetadata = PendingImportMetadata(), createdAt: Date = .now
  ) {
    self.id = id
    self.serverId = serverId
    self.state = state
    self.origin = origin
    self.sourceApp = sourceApp
    self.batchId = batchId
    self.batchPosition = batchPosition
    self.metadata = metadata
    self.createdAt = createdAt
    updatedAt = createdAt
    attemptCount = 0
  }

  enum CodingKeys: String, CodingKey {
    case id
    case serverId = "server_id"
    case state
    case origin
    case sourceApp = "source_app"
    case batchId = "batch_id"
    case batchPosition = "batch_position"
    case metadata
    case createdAt = "created_at"
    case updatedAt = "updated_at"
    case queuedAt = "queued_at"
    case uploadStartedAt = "upload_started_at"
    case heartbeatAt = "heartbeat_at"
    case acceptedAt = "accepted_at"
    case finishedAt = "finished_at"
    case seenAt = "seen_at"
    case attemptCount = "attempt_count"
    case uploadFilename = "upload_filename"
    case uploadReduced = "upload_reduced"
    case taskUuid = "task_uuid"
    case documentId = "document_id"
    case duplicateOf = "duplicate_of"
    case errorKind = "error_kind"
    case errorMessage = "error_message"
    case errorStatus = "error_status"
  }

  public static func databaseDateEncodingStrategy(for _: String) -> DatabaseDateEncodingStrategy {
    .timeIntervalSinceReferenceDate
  }

  public static func databaseDateDecodingStrategy(for _: String) -> DatabaseDateDecodingStrategy {
    .timeIntervalSinceReferenceDate
  }
}

/// The metadata a pending import is uploaded with, as edited on its draft.
///
/// References carry the name they had when picked, so what was sent still
/// reads after the tag or correspondent is deleted on the server.
public struct PendingImportMetadata: Codable, Sendable, Equatable {
  public struct Reference: Codable, Sendable, Equatable, Identifiable {
    public var id: UInt
    public var name: String

    public init(id: UInt, name: String) {
      self.id = id
      self.name = name
    }
  }

  public struct CustomFieldValue: Codable, Sendable, Equatable {
    public var field: Reference
    public var value: CustomFieldRawValue

    public init(field: Reference, value: CustomFieldRawValue) {
      self.field = field
      self.value = value
    }
  }

  public var title: String
  public var asn: UInt?
  public var created: Date?
  public var correspondent: Reference?
  public var documentType: Reference?
  public var storagePath: Reference?
  public var tags: [Reference]
  public var customFields: [CustomFieldValue]
  /// Upload under the source file's name instead of one derived from the title.
  public var useOriginalFilename: Bool
  /// Upload smaller copies of the images in place of the images.
  public var reducesImages: Bool

  public init(
    title: String = "", asn: UInt? = nil, created: Date? = nil,
    correspondent: Reference? = nil, documentType: Reference? = nil,
    storagePath: Reference? = nil, tags: [Reference] = [],
    customFields: [CustomFieldValue] = [], useOriginalFilename: Bool = false,
    reducesImages: Bool = false
  ) {
    self.title = title
    self.asn = asn
    self.created = created
    self.correspondent = correspondent
    self.documentType = documentType
    self.storagePath = storagePath
    self.tags = tags
    self.customFields = customFields
    self.useOriginalFilename = useOriginalFilename
    self.reducesImages = reducesImages
  }

  // Every key is optional on read, so a later build can add fields without a
  // migration and still read the rows an earlier one wrote.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
    asn = try container.decodeIfPresent(UInt.self, forKey: .asn)
    created = try container.decodeIfPresent(Date.self, forKey: .created)
    correspondent = try container.decodeIfPresent(Reference.self, forKey: .correspondent)
    documentType = try container.decodeIfPresent(Reference.self, forKey: .documentType)
    storagePath = try container.decodeIfPresent(Reference.self, forKey: .storagePath)
    tags = try container.decodeIfPresent([Reference].self, forKey: .tags) ?? []
    customFields =
      try container.decodeIfPresent([CustomFieldValue].self, forKey: .customFields) ?? []
    useOriginalFilename =
      try container.decodeIfPresent(Bool.self, forKey: .useOriginalFilename) ?? false
    reducesImages = try container.decodeIfPresent(Bool.self, forKey: .reducesImages) ?? false
  }
}

/// GRDB record for a row in the `pending_import_file` table: one source file
/// of a pending import, as copied into the import's directory.
public struct PendingImportFileRecord:
  FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable, Equatable, Identifiable
{
  public static let databaseTableName = "pending_import_file"

  public var id: UUID
  public var importId: UUID
  /// Order within the import, which is the page order of a combined PDF.
  public var position: Int
  public var originalFilename: String
  public var storedName: String
  public var byteSize: Int64
  public var pageCount: Int?
  /// Uniform type identifier.
  public var type: String

  public init(
    id: UUID = UUID(), importId: UUID, position: Int, originalFilename: String,
    storedName: String, byteSize: Int64, pageCount: Int? = nil, type: String
  ) {
    self.id = id
    self.importId = importId
    self.position = position
    self.originalFilename = originalFilename
    self.storedName = storedName
    self.byteSize = byteSize
    self.pageCount = pageCount
    self.type = type
  }

  enum CodingKeys: String, CodingKey {
    case id
    case importId = "import_id"
    case position
    case originalFilename = "original_filename"
    case storedName = "stored_name"
    case byteSize = "byte_size"
    case pageCount = "page_count"
    case type
  }
}

/// A pending import with its files, in order.
public struct PendingImport: Sendable, Equatable, Identifiable {
  public var record: PendingImportRecord
  public var files: [PendingImportFileRecord]

  public var id: UUID { record.id }

  public init(record: PendingImportRecord, files: [PendingImportFileRecord]) {
    self.record = record
    self.files = files
  }
}
