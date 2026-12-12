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
        try Self.rewriteCustomFields(db, field: field.id, serverID: serverID) { entries in
          for index in entries.values.indices where entries.values[index].field == field.id {
            if case .string(let option) = entries.values[index].value, removed.contains(option) {
              entries.values[index].value = .none
            }
          }
        }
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
        try Self.rewriteCustomFields(db, field: id, serverID: serverID) { entries in
          entries.values.removeAll { $0.field == id }
        }
      }
    }
  }

  /// Rewrites the custom fields of the documents that have `field`, and nothing
  /// else. `modified` stays the server's, so no list placement or watermark moves.
  private static func rewriteCustomFields(
    _ db: GRDB.Database, field: UInt, serverID: UUID,
    _ change: (inout CustomFieldRawEntryList) -> Void
  ) throws {
    let records = try DocumentRecord.fetchAll(
      db,
      sql: """
        SELECT * FROM document
        WHERE server_id = ?1 AND EXISTS (
          SELECT 1 FROM json_each(data, '$.customFields') e
          WHERE json_extract(e.value, '$.field') = ?2)
        """,
      arguments: [serverID, field])
    var rewritten: [UInt] = []
    for record in records {
      var changed = record
      change(&changed.payload.customFields)
      if changed != record {
        try changed.update(db)
        rewritten.append(record.id)
      }
    }
    try replaceDocumentAttributeRows(db, ids: rewritten, serverID: serverID)
  }
}
