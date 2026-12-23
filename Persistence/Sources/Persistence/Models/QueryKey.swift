import CryptoKit
import DataModel
import Foundation

/// Stable identity of a *cached query* — the key under which a list's ordered
/// membership is stored in `query_order` / `query_meta`.
///
/// The list is not always a saved view: it can be the default list, a saved view
/// with the user's sort changed, or a saved view plus an ad-hoc filter — each of
/// which the server answers with a *different ordered membership*. So a
/// server-replay query derives its key by hashing the **effective server query**
/// (the filter rules' query items + the sort), which is exactly what determines
/// the server's response. Keying on a saved-view id instead would collide all of
/// those.
///
/// Notes on correctness:
/// - The hash is **CryptoKit `SHA256`**, not Swift's `Hasher` — `Hasher` is
///   seeded per process, so a `Hasher`-derived key would change every launch and
///   never match yesterday's cached rows.
/// - The key is the hash's first 64 bits, as 16 hex digits. It is stored in
///   every `query_order` row and two of its indexes, and a device holds at most
///   a few hundred keys, so a collision is not a practical concern.
/// - The canonical input is `FilterRule.queryItems(for:)` (which already sorts
///   multi-value rule values) re-sorted as `name=value` lines, so it is
///   independent of dictionary iteration order. The sort is hashed as the
///   filter *resolves* it, so a filter following the app default and one
///   pinning the same value address the same cached query.
///
/// Virtual / client-defined views (``keptOffline``) use a ``init(sentinel:)``
/// well-known key instead of a hash, since they have no server query to
/// replay.
public struct QueryKey: Hashable, Sendable {
  public let rawValue: String

  public init(serverID: UUID, filter: FilterState) {
    let ordering = (filter.sortOrder.reverse ? "-" : "") + filter.sortField.rawValue
    // `.legacy` is used as a *canonical* encoding, not because the request will
    // use it: the same search is spelled `title_content`/`title__icontains`
    // pre-3.0 and `text`/`title_search` on 3.0+, and hashing whichever the
    // backend happens to want would move every key when a server upgrades.
    // Fixing the encoding keeps a query's identity stable across that upgrade.
    let ruleLines =
      FilterRule.queryItems(for: filter.rules(for: .legacy))
      .map { "\($0.name)=\($0.value ?? "")" }
      .sorted()
    let canonical = (["ordering=\(ordering)"] + ruleLines).joined(separator: "\n")

    var hasher = SHA256()
    hasher.update(data: Data(serverID.uuidString.utf8))
    hasher.update(data: Data([0]))  // domain separator
    hasher.update(data: Data(canonical.utf8))
    rawValue = hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  /// A well-known, non-hashed key for a virtual/local view.
  public init(sentinel: String) {
    rawValue = sentinel
  }

  /// The local *Kept offline* view: the documents the user keeps on the
  /// device, served from the `kept_offline` table rather than `query_order`.
  /// Nothing fills it, so it never enters the reachability sweep's set.
  public static let keptOffline = QueryKey(sentinel: "local:kept-offline")

  /// The key a local view is served under.
  public init(localView: LocalView) {
    switch localView {
    case .keptOffline: self = .keptOffline
    }
  }

  /// Rehydrate a key already on disk (a `query_meta` / `query_order` row's
  /// `query_key`). Package-internal: outside `Persistence` a key is only ever
  /// *derived* — from a filter or as a sentinel — and reading one back is the
  /// reachability sweep's business, not a consumer's.
  init(stored rawValue: String) {
    self.rawValue = rawValue
  }
}
