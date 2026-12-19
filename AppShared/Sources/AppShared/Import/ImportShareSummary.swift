import Foundation
import Persistence

extension ImportActivitySnapshot {
  /// The row of a pending import, whichever section it is in.
  public func item(forImport id: UUID) -> ImportActivityItem? {
    for items in sections.values {
      if let item = items.first(where: { $0.id == .pendingImport(id) }) {
        return item
      }
    }
    return nil
  }
}

/// How the imports one share saved for upload stand: what the Share
/// Extension shows before it closes.
public struct ImportShareSummary: Equatable, Sendable {
  /// The imports in the order they were saved. One that no longer exists is
  /// left out.
  public let items: [ImportActivityItem]

  public init(ids: [UUID], snapshot: ImportActivitySnapshot) {
    items = ids.compactMap { snapshot.item(forImport: $0) }
  }

  /// Whether the server has the import's file.
  public static func isUploaded(_ item: ImportActivityItem) -> Bool {
    guard let state = item.pending?.record.state else { return false }
    return !PendingImportRecord.State.unsent.contains(state)
  }

  /// The imports the server has accepted.
  public var uploaded: Int { items.count(where: Self.isUploaded) }

  /// The imports that still exist only on this device: waiting, uploading
  /// or failed. The app takes them over.
  public var unfinished: Int { items.count - uploaded }

  public var isComplete: Bool { !items.isEmpty && unfinished == 0 }

  /// Bytes sent and to send, over the uploads this process knows the size
  /// of: an accepted import counts in full.
  public var bytes: (sent: Int64, total: Int64) {
    var sent: Int64 = 0
    var total: Int64 = 0
    for item in items {
      guard let pending = item.pending else { continue }
      let size = item.progress?.totalBytes ?? pending.byteSize
      total += size
      sent += Self.isUploaded(item) ? size : item.progress?.sentBytes ?? 0
    }
    return (sent, total)
  }

  public static func == (lhs: Self, rhs: Self) -> Bool { lhs.items == rhs.items }
}
