import Foundation

/// What the document sweep compares against a cached document: `modified`, and
/// the references the server can change without moving it.
public struct DocumentSyncSnapshot: Sendable, Equatable {
  public var id: UInt
  public var modified: Date?
  public var correspondent: UInt?
  public var documentType: UInt?
  public var storagePath: UInt?
  public var owner: Owner
  public var tags: [UInt]
  public var customFields: CustomFieldRawEntryList

  public init(
    id: UInt, modified: Date?, correspondent: UInt?, documentType: UInt?, storagePath: UInt?,
    owner: Owner, tags: [UInt], customFields: CustomFieldRawEntryList
  ) {
    self.id = id
    self.modified = modified
    self.correspondent = correspondent
    self.documentType = documentType
    self.storagePath = storagePath
    self.owner = owner
    self.tags = tags
    self.customFields = customFields
  }

  public init(_ document: Document) {
    self.init(
      id: document.id, modified: document.modified, correspondent: document.correspondent,
      documentType: document.documentType, storagePath: document.storagePath,
      owner: document.owner, tags: document.tags, customFields: document.customFields)
  }
}
