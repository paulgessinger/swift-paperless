import Foundation
import GRDB

/// Where the cached documents hold the ids of one kind of element: a
/// `document` column, or rows of `document_tag` or `document_custom_field`.
enum DocumentElementReference {
  case tag, correspondent, documentType, storagePath, customField

  /// The reference documents hold to the elements of `record`'s table, or
  /// `nil` if they hold none.
  init?(_ record: any ElementRecord.Type) {
    switch record {
    case is TagRecord.Type: self = .tag
    case is CorrespondentRecord.Type: self = .correspondent
    case is DocumentTypeRecord.Type: self = .documentType
    case is StoragePathRecord.Type: self = .storagePath
    case is CustomFieldRecord.Type: self = .customField
    default: return nil
    }
  }

  private var location: (table: String, column: String) {
    switch self {
    case .tag: ("document_tag", "tag_id")
    case .customField: ("document_custom_field", "field_id")
    case .correspondent: ("document", "correspondent_id")
    case .documentType: ("document", "document_type_id")
    case .storagePath: ("document", "storage_path_id")
    }
  }

  /// Take element `id` off every cached document that refers to it, leaving
  /// their `modified` alone, as the server does when the element is deleted.
  /// One statement, whatever the number of documents.
  func remove(_ db: GRDB.Database, id: UInt, serverID: UUID) throws {
    let (table, column) = location
    let sql =
      table == "document"
      ? "UPDATE document SET \(column) = NULL WHERE server_id = ? AND \(column) = ?"
      : "DELETE FROM \(table) WHERE server_id = ? AND \(column) = ?"
    try db.execute(sql: sql, arguments: [serverID, id])
  }

  /// Whether a cached document refers to one of the elements `ids`.
  func exists(_ db: GRDB.Database, ids: Set<UInt>, serverID: UUID) throws -> Bool {
    guard !ids.isEmpty else { return false }
    let (table, column) = location
    let list = "[" + ids.map { String($0) }.joined(separator: ",") + "]"
    return try Bool.fetchOne(
      db,
      sql: """
        SELECT EXISTS (
          SELECT 1 FROM \(table)
          WHERE server_id = ? AND \(column) IN (SELECT value FROM json_each(?)))
        """,
      arguments: [serverID, list]) ?? false
  }
}
