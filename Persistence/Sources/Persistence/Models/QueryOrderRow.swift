import Foundation
import GRDB

/// One ordered membership entry of a cached query (`query_order` table).
/// `position` is the server-order index (0-based, gappy after a deletion — gaps
/// are made invisible by windowing on ordered row offset, not by renumbering).
struct QueryOrderRow: FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable, Equatable
{
  static let databaseTableName = "query_order"

  var serverId: UUID
  var queryKey: String
  var position: Int
  var remoteId: UInt
  /// The document's `modified` (reference-date seconds) this placement accounts
  /// for; `nil` if unknown.
  var placedModified: Double? = nil

  enum CodingKeys: String, CodingKey {
    case serverId = "server_id"
    case queryKey = "query_key"
    case position
    case remoteId = "remote_id"
    case placedModified = "placed_modified"
  }
}

/// Per-query bookkeeping (`query_meta` table): the server-reported total (which
/// survives local deletion gaps) and the counters that say whether the cached
/// order is stale.
struct QueryMetaRow: FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable, Equatable {
  static let databaseTableName = "query_meta"

  var serverId: UUID
  var queryKey: String
  var totalCount: UInt?
  var filledAt: Date?
  /// Bumped by every mark.
  var orderGeneration: Int
  /// The generation the stored order accounts for.
  var orderBasis: Int

  var orderStale: Bool { orderGeneration > orderBasis }

  enum CodingKeys: String, CodingKey {
    case serverId = "server_id"
    case queryKey = "query_key"
    case totalCount = "total_count"
    case filledAt = "filled_at"
    case orderGeneration = "order_generation"
    case orderBasis = "order_basis"
  }
}

/// A list's mark counter, captured by a whole-order rewrite before its request
/// and handed to its write as the basis of the order it stores.
public struct QueryOrderGeneration: Equatable, Sendable {
  let value: Int

  init(_ value: Int) { self.value = value }

  public static let initial = QueryOrderGeneration(0)
}

/// When a list was last put on screen (`query_meta.viewed_at`), as a record of
/// its own over the same table.
///
/// Kept off ``QueryMetaRow`` on purpose. A record's `upsert` sets only the
/// columns it encodes, so every page write leaves this stamp alone, and stamping
/// leaves the fill bookkeeping alone. Nothing has to carry either forward.
struct QueryViewedRow: FetchableRecord, PersistableRecord, TableRecord, Codable, Sendable,
  Equatable
{
  static let databaseTableName = "query_meta"

  var serverId: UUID
  var queryKey: String
  var viewedAt: Date?

  enum CodingKeys: String, CodingKey {
    case serverId = "server_id"
    case queryKey = "query_key"
    case viewedAt = "viewed_at"
  }
}

/// Public status of a cached query, surfaced to the list view-model: the
/// server's `totalCount` (what the count pill shows — the list renders only the
/// locally-loaded prefix, so this is not a scroll extent), how many rows are
/// locally present (`localCount`, reflects deletion gaps), whether the cached
/// order is stale under the active sort, and whether it is the query's complete
/// membership.
public struct QueryStatus: Equatable, Sendable {
  public var totalCount: UInt?
  public var localCount: Int
  public var orderStale: Bool
  /// A fill paged this query to the end — or a kept saved view's sync wrote
  /// its full order after fetching its rows — (`query_meta.filled_at` is
  /// stamped) and nothing has cut its tail since. `false` for a never-completed
  /// key, for one whose last fill stopped short (page 1's replace clears the
  /// stamp, so only a complete pass sets it again), and for one a storage cap
  /// truncated (the stamp survives that, but the order no longer reaches the
  /// total). The list uses this to tell a truncated cache from a complete one
  /// when its fill fails.
  public var isComplete: Bool
  /// When a fill or kept-view sync last completed this query; `nil` if none has
  /// since the last fill started.
  public var filledAt: Date?
  /// Advances on every mark, so an observer sees a new mark on an order that
  /// is already stale.
  public var orderGeneration: QueryOrderGeneration

  public init(
    totalCount: UInt?, localCount: Int, orderStale: Bool, isComplete: Bool = false,
    filledAt: Date? = nil, orderGeneration: QueryOrderGeneration = .initial
  ) {
    self.totalCount = totalCount
    self.localCount = localCount
    self.orderStale = orderStale
    self.isComplete = isComplete
    self.filledAt = filledAt
    self.orderGeneration = orderGeneration
  }

  /// Whether the order is the query's whole membership as of `date` or later.
  public func isComplete(since date: Date) -> Bool {
    guard isComplete, let filledAt else { return false }
    return filledAt >= date
  }
}
