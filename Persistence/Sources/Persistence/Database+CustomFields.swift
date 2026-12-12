import DataModel
import Foundation
import GRDB

/// Write-through for custom field definitions that also takes removed values out of
/// the cached documents. The server often does that without bumping `modified`, so
/// the changed-documents delta can't be relied on to bring it in, and it rejects
/// saving a document that still has them.
///
/// Only for writes the server accepted. A difference a sync finds must not come
/// here: it can equally mean that the cached definition is the outdated side.
extension Database {
  /// Writes `field` and clears the values of the select options that were in
  /// `previous` and are gone from it.
  ///
  /// - Parameter previous: the definition as it was cached before the request.
  ///   Values of any other unknown option stay: it may have been added elsewhere,
  ///   and a full save of the document would erase the value on the server.
  public func saveCustomField(
    _ field: CustomField, previous: CustomField?, serverID: UUID
  ) async throws {
    let removed = Set((previous?.extraData.selectOptions ?? []).map(\.id))
      .subtracting(field.extraData.selectOptions.map(\.id))
    try await wrappingAsync("saveCustomField") {
      try await writer.write { db in
        try CustomFieldRecord(serverId: serverID, domain: field).upsert(db)
        guard field.dataType == .select, !removed.isEmpty else { return }
        try db.execute(
          literal: """
            UPDATE document_custom_field SET value = 'null'
            WHERE server_id = \(serverID) AND field_id = \(field.id)
              AND json_type(value) = 'text' AND value ->> '$' IN \(removed)
            """)
      }
    }
  }

  /// Deletes the definition, and its entry in every cached document.
  public func deleteCustomField(id: UInt, serverID: UUID) async throws {
    try await wrappingAsync("deleteCustomField") {
      try await writer.write { db in
        try CustomFieldRecord
          .filter(Column("server_id") == serverID && Column("id") == id)
          .deleteAll(db)
        try db.execute(
          sql: "DELETE FROM document_custom_field WHERE server_id = ? AND field_id = ?",
          arguments: [serverID, id])
      }
    }
  }
}
