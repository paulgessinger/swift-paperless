import DataModel
import Foundation
import GRDB

/// An element a document refers to by id, outside its custom fields.
public enum DocumentReference: Sendable, CaseIterable {
  case tag, correspondent, documentType, storagePath
}

/// Write-through for deleting an element that also takes it off the cached
/// documents. The server does that without bumping `modified`, so the
/// changed-documents delta doesn't bring it in.
///
/// Only for deletes the server accepted, like `Database+CustomFields`.
extension Database {
  /// Deletes the element, and the reference to it in every cached document.
  /// `modified` stays the server's, so no list placement or watermark moves.
  public func deleteElement(_ reference: DocumentReference, id: UInt, serverID: UUID)
    async throws
  {
    try await wrappingAsync("deleteElement(\(reference))") {
      try await writer.write { db in
        let table: String
        // The documents that refer to the element, by the attribute columns
        // and `document_tag`.
        let referring: String
        switch reference {
        case .tag:
          table = TagRecord.databaseTableName
          referring = """
            id IN (SELECT document_id FROM document_tag WHERE server_id = ?1 AND tag_id = ?2)
            """
        case .correspondent:
          table = CorrespondentRecord.databaseTableName
          referring = "correspondent = ?2"
        case .documentType:
          table = DocumentTypeRecord.databaseTableName
          referring = "document_type = ?2"
        case .storagePath:
          table = StoragePathRecord.databaseTableName
          referring = "storage_path = ?2"
        }
        try db.execute(
          sql: "DELETE FROM \(table) WHERE server_id = ?1 AND id = ?2", arguments: [serverID, id])

        let records = try DocumentRecord.fetchAll(
          db, sql: "SELECT * FROM document WHERE server_id = ?1 AND \(referring)",
          arguments: [serverID, id])
        for var record in records {
          switch reference {
          case .tag: record.payload.tags.removeAll { $0 == id }
          case .correspondent: record.payload.correspondent = nil
          case .documentType: record.payload.documentType = nil
          case .storagePath: record.payload.storagePath = nil
          }
          // The whole record, so the attribute columns follow `data`.
          try record.update(db)
        }
        try Self.replaceDocumentAttributeRows(db, ids: records.map(\.id), serverID: serverID)
      }
    }
  }
}
