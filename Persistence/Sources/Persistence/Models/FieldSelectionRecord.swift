import Foundation
import GRDB

/// GRDB record for a row in the `field_selection` table: the field keys picked
/// for one surface of a server, in display order.
struct FieldSelectionRecord:
  FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable, Equatable
{
  static let databaseTableName = "field_selection"

  var serverId: UUID
  var surface: String
  var fields: [String]

  enum CodingKeys: String, CodingKey {
    case serverId = "server_id"
    case surface
    case fields
  }
}
