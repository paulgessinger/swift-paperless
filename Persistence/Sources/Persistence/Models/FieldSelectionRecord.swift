import Foundation
import GRDB

/// GRDB record for a row in the `field_selection` table: the field keys picked
/// for one surface of a server, in display order.
public struct FieldSelectionRecord:
  FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable, Equatable
{
  public static let databaseTableName = "field_selection"

  public var serverId: UUID
  public var surface: String
  public var fields: [String]

  enum CodingKeys: String, CodingKey {
    case serverId = "server_id"
    case surface
    case fields
  }
}
