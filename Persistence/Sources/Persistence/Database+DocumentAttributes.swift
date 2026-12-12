import DataModel
import Foundation
import GRDB

extension DocumentRecord {
  /// The record of a document with these attributes, with placeholders for
  /// everything else: the comparable form of ``DocumentAttributes``.
  ///
  /// Invariant: attributes are compared only as what a record encodes them to.
  /// A cached row was encoded from a full document by `encode(to:)`, and
  /// `Database.documentIDsDiffering` encodes this record the same way, so the
  /// two sides can differ only where the attributes do, not in how a value is
  /// represented (a missing owner, a number's spelling).
  init(serverId: UUID, attributes: DocumentAttributes) {
    self.init(
      serverId: serverId, id: attributes.id, title: "", asn: nil, notesCount: 0,
      currentVersionID: attributes.id, modified: attributes.modified,
      payload: Payload(
        documentType: attributes.documentType, correspondent: attributes.correspondent,
        created: Date(timeIntervalSinceReferenceDate: 0), tags: attributes.tags, added: nil,
        originalFileName: nil, archivedFileName: nil, mimeType: nil,
        storagePath: attributes.storagePath, owner: attributes.owner, pageCount: nil,
        customFields: attributes.customFields, versions: [], permissions: nil))
  }
}

extension Database {
  /// The columns of `document` that ``DocumentAttributes`` covers.
  private static let comparedColumns = [
    "correspondent", "document_type", "storage_path", "owner", "modified",
  ]

  /// Which of `attributes` have a cached row that differs from them: in
  /// `modified`, correspondent, document type, storage path or owner, in the
  /// set of tags, or in the custom field values by field. Documents without a
  /// row are left out. One read transaction.
  ///
  /// The row side is the attribute columns and tables; `data` is not decoded.
  /// See `DocumentRecord.init(serverId:attributes:)` for the other side.
  public func documentIDsDiffering(
    from attributes: [DocumentAttributes], serverID: UUID
  ) async throws -> [UInt] {
    guard !attributes.isEmpty else { return [] }
    return try await wrappingAsync("documentIDsDiffering") {
      try await writer.read { db in
        var differing: [UInt] = []
        // In slices, so the JSON argument stays small.
        for start in stride(from: 0, to: attributes.count, by: 500) {
          let slice = attributes[start..<min(start + 500, attributes.count)]
          differing += try Self.documentIDsDiffering(db, from: slice, serverID: serverID)
        }
        return differing
      }
    }
  }

  private static func documentIDsDiffering(
    _ db: GRDB.Database, from attributes: ArraySlice<DocumentAttributes>, serverID: UUID
  ) throws -> [UInt] {
    var expected: [UInt: [String: DatabaseValue]] = [:]
    var entries: [String] = []
    for attribute in attributes {
      // A value the record cannot encode is in no row either, so there is
      // nothing to compare it with.
      guard
        let columns = try? DocumentRecord(serverId: serverID, attributes: attribute)
          .databaseDictionary,
        let data = columns["data"].flatMap({ String.fromDatabaseValue($0) })
      else { continue }
      expected[attribute.id] = columns
      entries.append("{\"id\":\(attribute.id),\"data\":\(data)}")
    }

    // `p.value` holds one document's `data` as the record encodes it, and the
    // subqueries read it with the expressions `replaceDocumentAttributeRows`
    // fills the tables with, so a value has the storage class and text it has
    // in its row. Tags compare as sets. Custom fields compare by field: the
    // server allows one instance of a field per document.
    //
    // `CROSS JOIN` fixes the join order: one primary-key lookup per listed
    // document. Left to the planner, the join scanned the JSON once per row.
    let rows = try Row.fetchAll(
      db.cachedStatement(
        sql: """
          SELECT d.id, d.correspondent, d.document_type, d.storage_path, d.owner, d.modified,
            EXISTS (
              SELECT 1 FROM json_each(p.value, '$.data.tags') t
              WHERE NOT EXISTS (
                SELECT 1 FROM document_tag x
                WHERE x.server_id = d.server_id AND x.document_id = d.id AND x.tag_id = t.value))
            OR EXISTS (
              SELECT 1 FROM document_tag x
              WHERE x.server_id = d.server_id AND x.document_id = d.id
                AND x.tag_id NOT IN (SELECT value FROM json_each(p.value, '$.data.tags')))
            OR EXISTS (
              SELECT 1 FROM json_each(p.value, '$.data.customFields') e
              WHERE NOT EXISTS (
                SELECT 1 FROM document_custom_field c
                WHERE c.server_id = d.server_id AND c.document_id = d.id
                  AND c.field_id = json_extract(e.value, '$.field')))
            OR EXISTS (
              SELECT 1 FROM document_custom_field c
              WHERE c.server_id = d.server_id AND c.document_id = d.id
                AND NOT EXISTS (
                  SELECT 1 FROM json_each(p.value, '$.data.customFields') e
                  WHERE json_extract(e.value, '$.field') = c.field_id
                    AND json_extract(e.value, '$.value') IS c.value))
            AS rows_differ
          FROM json_each(?2) p
          CROSS JOIN document d ON d.server_id = ?1 AND d.id = json_extract(p.value, '$.id')
          """),
      arguments: [serverID, "[" + entries.joined(separator: ",") + "]"])

    return rows.compactMap { row in
      let id: UInt = row["id"]
      guard let columns = expected[id] else { return nil }
      // In Swift, not SQL: the row's `modified` is the `Double` the record
      // bound, which a detour through JSON text may not reproduce exactly.
      let differs =
        row["rows_differ"] as Bool
        || comparedColumns.contains { (row[$0] as DatabaseValue) != (columns[$0] ?? .null) }
      return differs ? id : nil
    }
  }
}
