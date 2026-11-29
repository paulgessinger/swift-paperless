//
//  OfflineBrowsingMode.swift
//  DataModel
//

/// How aggressively the offline cache fills a given server's documents.
///
/// Every document's metadata row is cached in every mode (the one-time seed,
/// then the delta); the mode decides the rest.
///
/// - `recentlyBrowsed`: only the lists the user actually opens are cached
///   (the on-open eager fill), and only kept documents' files download.
/// - `libraryText`: like `recentlyBrowsed`, and every document's text is
///   downloaded and kept, and its notes and file metadata, without its PDF or
///   thumbnail.
/// - `entireLibrary`: a proactive fill caches every saved view, the default
///   list, every document's details and every file, so the whole library
///   browses offline even if never opened.
/// `SyncPlan` turns the mode into the phases a pass runs.
///
/// **Per-server**: persisted on each server's connection record
/// (`ConnectionRecord.offlineBrowsingMode`) — a large work server can stay
/// *recently browsed* while a personal server goes *entire library*. As durable
/// user config it survives a cache wipe (unlike the regenerable per-server sync
/// cursors, which live in `server_sync_state`).
public enum OfflineBrowsingMode: String, Codable, CaseIterable, Sendable {
  case recentlyBrowsed
  case libraryText
  case entireLibrary
}

extension OfflineBrowsingMode {
  /// Whether the text of every document stays on the device, exempt from the
  /// storage budget.
  public var keepsLibraryContents: Bool {
    switch self {
    case .recentlyBrowsed: false
    case .libraryText, .entireLibrary: true
    }
  }

  /// The same for every document's archive PDF and thumbnail.
  public var keepsLibraryFiles: Bool {
    switch self {
    case .recentlyBrowsed, .libraryText: false
    case .entireLibrary: true
    }
  }

  /// What a newly added connection starts at. Deliberately not size-adaptive:
  /// a proactive whole-library download is opt-in. `OfflineLibrarySize` still
  /// decides whether the Offline & Sync screen *recommends* `.entireLibrary`.
  public static let initial: OfflineBrowsingMode = .recentlyBrowsed
}
