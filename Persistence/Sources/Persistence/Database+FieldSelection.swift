import Foundation
import GRDB

/// Which document fields each surface of a server shows. A surface is a screen
/// with a selection, such as `detail` (AppShared's `FieldSurface`).
extension Database {
  /// Stores the field keys picked for a surface, in display order. `nil` goes
  /// back to the surface's default.
  public func setFieldSelection(
    _ fields: [String]?, surface: String, serverID: UUID
  ) async throws {
    try await wrappingAsync("setFieldSelection") {
      try await configuration.write { db in
        if let fields {
          try FieldSelectionRecord(serverId: serverID, surface: surface, fields: fields).save(db)
        } else {
          _ =
            try FieldSelectionRecord
            .filter(Column("server_id") == serverID && Column("surface") == surface)
            .deleteAll(db)
        }
      }
    }
  }

  /// Live selections of a server, by surface. A surface without one shows its
  /// default.
  public func observeFieldSelections(
    serverID: UUID
  ) -> AsyncThrowingStream<[String: [String]], Error> {
    let observation =
      ValueObservation
      .tracking { db in
        try FieldSelectionRecord.filter(Column("server_id") == serverID).fetchAll(db)
      }
      .removeDuplicates()
      .map { records in
        Dictionary(records.map { ($0.surface, $0.fields) }, uniquingKeysWith: { first, _ in first })
      }
    return stream(observation, in: configuration)
  }
}
