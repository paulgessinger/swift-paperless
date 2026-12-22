//
//  CachingRepository.swift
//  AppShared
//
//  A `Repository` decorator that serves the small "element" collections (tags,
//  correspondents, document types, storage paths, saved views, users, groups,
//  custom fields, current user / UI settings, server config) from the local
//  GRDB cache, and exposes a separate `sync` (network → DB) via
//  `CachingBackend`.
//
//  Layering: this sits *outside* `NeedsAuthRepository` —
//  `CachingRepository(wrapping: NeedsAuthRepository(wrapping: ApiRepository))` —
//  so reads come from the cache while `sync`'s network calls still flow through
//  the 401 → needs-auth interception.
//
//  Read methods are pure cache reads and never hit the network, except the
//  single-element getters (`tag(id:)` etc.) which fall back to the network +
//  write-through to resolve a referenced id absent from the cached set.
//  Element mutations are pessimistic: forward to the server, then write the
//  confirmed value through to the cache. Everything document/task related is
//  forwarded unchanged — those caches are later stages.
//

import Common
import DataModel
import Foundation
import Networking
import Persistence
import SwiftUI
import os

/// Policy for the proactive per-document detail fill. Non-generic for the same
/// reason as ``LibraryCoverage``.
enum DetailFillPolicy {
  /// How many detail requests the fill keeps in flight, as many as the
  /// library file downloads.
  static let concurrency = 8
}

enum DocumentSweepPolicy {
  /// How long the document sweep waits after a completed attribute comparison
  /// before it compares again. Passes in between list ids only.
  static let attributeComparisonInterval: TimeInterval = 3600
}

enum ContentFillPolicy {
  /// How many documents' texts one request of the content fill asks for. A
  /// long document's text runs to megabytes.
  static let batchSize = 25
}

/// One request of the detail fill.
enum DetailFetch: Sendable {
  case metadata(UInt)
  case notes(UInt)
}

/// Freshness policy for the per-server proactive full-library fill.
///
/// The fill is skipped while the last-completed timestamp (in `server_sync_state`)
/// is younger than ``maxAge``, so it runs once and then re-runs only as a periodic
/// backstop — in particular a cold launch after a long quiet period (few/no
/// activation sweeps) finds a stale marker and re-fills. Non-generic so the
/// `static` constant is legal (it wouldn't be on the generic `CachingRepository`).
enum LibraryCoverage {
  /// Re-run the full fill at most this often as a backstop (the cheap activation
  /// sweeps keep things current in between). Daily rather than weekly: the delta
  /// and the membership sweep carry freshness, so a full pass mostly re-confirms
  /// membership — and this interval also bounds how long any gap they miss can
  /// persist.
  static let maxAge: TimeInterval = 24 * 60 * 60

  static func isFresh(_ completedAt: Date?, now: Date = Date()) -> Bool {
    guard let completedAt else { return false }
    return now.timeIntervalSince(completedAt) < maxAge
  }
}

/// Retention policy for the per-server reachability GC of cached query keys.
/// Non-generic so the `static` constant is legal (it wouldn't be on the generic
/// `CachingRepository`), same as ``LibraryCoverage`` above.
enum QueryRetentionPolicy {
  /// How many *ad-hoc* query keys — a filter/sort combination that is neither
  /// the default list nor a saved view — survive the sweep: the ones requested
  /// last, then the most recently completed. Best effort, since the requests
  /// are remembered only up to ``requestedCap`` and not across launches.
  ///
  /// Few, because each pause while typing a search makes one, and each costs a
  /// `query_order` row per matching document — most of the library for the
  /// first letters. They only make going back to a recent search immediate;
  /// without the server, the device evaluates most filters itself.
  static let adHocCap = 6

  /// How many requested keys of any kind a repository remembers. Larger than
  /// ``adHocCap``, since a library fill requests every saved view and would
  /// otherwise push out the ad-hoc list on screen.
  static let requestedCap = 20
}

/// How a detail-fill or content-fill pass that ran to the end left things.
public struct DetailFillOutcome: Sendable {
  /// The first failure this pass hit that is worth surfacing (see
  /// `SyncFailureClass.firstSurfaced`); `nil` if nothing failed, or only for
  /// reasons that aren't shown (offline, 401/403).
  public var failure: (any Error)?

  /// How many fetches failed in this pass, whatever the reason. Those
  /// documents are still missing, and the next pass tries them again.
  public var failed: Int

  /// The pass stopped early because free space fell below the floor.
  public var lowStorage = false

  public static let complete = DetailFillOutcome(failure: nil, failed: 0)
}

/// What a membership rewrite does about ids with no cached `document` row.
enum MembershipHydration {
  /// Leave them skeletons for the library fill.
  case deferToFill
  /// Fetch the missing ones among the first `window` ids, in one request.
  case window(Int)
}

enum MembershipRewriteOutcome: Equatable {
  case rewritten
  /// A fill owns the key and writes a better ordering.
  case leftToFill
  /// A fill took the key over, or a newer rewrite landed first.
  case takenOver

  var reason: String {
    switch self {
    case .rewritten: "rewritten"
    case .leftToFill: "is mid-fill"
    case .takenOver: "was taken over mid-write"
    }
  }
}

/// The cache control surface the store reaches for, kept off the `Repository`
/// protocol (which stays technology-agnostic). A repository that isn't a
/// `CachingBackend` (preview, Share Extension, tests) makes the store fall back
/// to direct-network behavior.
/// Which view of a library fill may still report its pages.
@MainActor
private final class FillReportGate {
  var index: Int?
}

/// Reports a query fill's progress page by page: the rows written so far and
/// the server's total, if known.
public typealias QueryFillPageReporter = @Sendable (_ position: Int, _ total: UInt?) -> Void

@MainActor
public protocol CachingBackend: AnyObject, Sendable {
  /// Fetch the permissions / UI-settings singleton and write it to the cache.
  ///
  /// Called immediately before ``syncElements(progress:)``, as its own step so
  /// the caller can record its outcome independently of the element phase.
  func syncUISettings() async throws

  /// Fetch every element collection from the network and reconcile it into the
  /// local cache. Throws if the sync as a whole fails (e.g. offline); a single
  /// resource the user lacks permission for is skipped, not fatal.
  ///
  /// Gated on the *cached* permission matrix, which ``syncUISettings()`` has
  /// just refreshed — or failed to, leaving the last known one, or none at all.
  func syncElements(progress: SyncProgressReporter?) async throws

  /// Eager full-fill of a document list: await page 1 (so the first
  /// window + an exact count land synchronously), write it as the query's order,
  /// then background-page the rest of the query to the cache. The returned
  /// ``QueryFillHandle`` carries the `QueryKey` the list observes and a cancel
  /// handle for the in-flight fill. Throws if page 1 fails (offline → the list
  /// falls back to whatever is already cached).
  ///
  /// **Deliberately not capped by `OfflineBrowsingMode`.** Scrolling only widens
  /// the observed prefix over local rows — it makes no network call — so a size
  /// cap here would become a hard ceiling on what is reachable *even online*.
  /// Removing that ceiling needs a real on-scroll fetch trigger (R3b), not a
  /// cap; until users ask for it, every opened view eager-fills in full.
  ///
  /// `category` says who asked: the same code serves an interactive list open
  /// and the proactive library sweep, and the transfer meter has to tell those
  /// apart. It is a parameter rather than the ambient task-local because the
  /// paging runs on a detached task, which inherits no task-local.
  ///
  /// `onPage` is called off the main actor after each page is written, with
  /// the rows written so far and the server's total.
  func fillQuery(
    filter: FilterState, category: TransferCategory, onPage: QueryFillPageReporter?
  ) async throws -> QueryFillHandle

  /// Suspend until nothing is writing `key`'s cached order: no fill, and no
  /// membership or reachability sweep holding the key.
  ///
  /// How a list follows a fill that took its query over. The newer fill cancels
  /// the list's and the list never sees its handle, so it waits here for the
  /// key to settle and then reads the cache's completeness. Follows successive
  /// owners (a fill drained by yet another one), and returns early if the
  /// calling task is cancelled.
  func waitForQueryWriters(_ key: QueryKey) async

  /// Proactive one-time coverage fill (*Entire library*): page the
  /// default list and every saved view, stamping rows `.full`, so the whole
  /// active-server library browses offline even if never opened. Sequential
  /// (one query's background paging completes before the next starts). Guarded by
  /// a per-server freshness marker so it runs once and re-runs only as a periodic
  /// backstop; `force` ignores the marker. A failing view doesn't abort the
  /// sweep and still advances the marker — one rejected saved view would
  /// otherwise pin "last full sync" at Never — but a pass in which *every* view
  /// failed advances nothing, so it retries.
  func fillLibrary(force: Bool, progress: SyncProgressReporter?) async throws

  /// One-time metadata seed, in both offline modes: page the default list to
  /// the end, so every document the server lists has a row. A no-op once that
  /// list has been paged to the end; the delta keeps the rows complete from
  /// there. Also a no-op with the cache in memory. Throws when the fill fails or
  /// is cancelled.
  func seedLibrary(progress: SyncProgressReporter?) async throws

  /// Proactive per-document detail fill: give every
  /// cached document its notes and file-metadata so it's fully renderable
  /// offline even if never opened. Zero-note documents are seeded from the
  /// list payload's notes *count* for free (no request); only documents that
  /// actually have notes, and versions whose `/metadata/` isn't cached, cost a
  /// request. Driven off what's still missing, so it resumes rather than
  /// restarts; uncapped, reporting progress, stopped only by cancellation. Runs
  /// after the pass that caches the rows.
  ///
  /// A document whose `/notes/` or `/metadata/` fails doesn't abort the pass,
  /// and is tried again on the next one. Throws when cancelled or when the
  /// cache can't say what's missing; otherwise the pass ran to the end.
  @discardableResult
  func fillDocumentDetails(progress: SyncProgressReporter?) async throws -> DetailFillOutcome

  /// Fetch the full text of every document in `scope` where it is missing or
  /// older than the document's `modified`.
  /// In batches, newest first; uncapped, reporting progress, stopped by
  /// cancellation or by `hasRoom` turning false before a batch. A batch that
  /// fails doesn't abort the pass, and each document is asked for once per
  /// pass, whether its text came back fresh or not. Throws when cancelled or
  /// when the cache can't say what's missing.
  @discardableResult
  func fillContents(
    scope: LibraryFileScope, progress: SyncProgressReporter?, hasRoom: @MainActor () -> Bool
  ) async throws -> DetailFillOutcome

  /// Rebuild the cached membership (`query_order`) of the default list and every
  /// saved view from the cheap Tier-0 id projection, so documents that newly
  /// entered a view appear offline. Only ids with a cached `document` row are
  /// added (their detail arrives via R3δ in the same reconcile). No-op unless
  /// *Entire library* is enabled.
  func reconcileSavedViewMembership(progress: SyncProgressReporter?) async throws

  /// Re-sync one list's cached membership from the Tier-0 id projection, and
  /// fetch the objects missing from its first `window` rows, so the list on
  /// screen shows no placeholders afterwards. What a list does when its order
  /// goes stale.
  ///
  /// - Returns: `false` if the rewrite didn't stand (a fill owns the key, or a
  ///   newer rewrite landed first).
  @discardableResult
  func refreshQueryMembership(filter: FilterState, window: Int) async throws -> Bool

  /// Reachability GC for cached query keys: delete `query_order` / `query_meta`
  /// / `query_sync_error` for every key that is no longer reachable (the default
  /// list, the current saved views, a bounded LRU of recent ad-hoc filters,
  /// anything in use right now). Document rows stay. Runs in *both* offline
  /// modes — an ad-hoc filter leaves a key behind either way.
  func collectUnreachableQueries() async throws

  /// Document sweep (R2): list every document of the server and make the
  /// cached rows match the list. No-op when nothing is cached and the seed has
  /// yet to run.
  ///
  /// Every cached document absent from the set, and not returned when asked
  /// for by id, is dropped — `deleteDocuments`
  /// explicitly prunes it from every cached `query_order` too (there is no FK
  /// from `document` to `query_order`, dropped in migration V6 so a row can
  /// dangle as a skeleton). Paperless has no deletion feed, so this periodic
  /// sweep is how deletes (and trashings) disappear locally.
  ///
  /// Every listed document without a row is fetched, except a kept one, which
  /// ``reconcileKeptOffline(progress:)`` fetches. These are the documents that became visible without a
  /// newer `modified`, which the delta cannot see: restored from the trash, or
  /// newly permitted to this user. Skipped until the one-time seed
  /// (``seedLibrary(progress:)``) has finished, because until then a missing
  /// row is one the seed has not reached.
  ///
  /// When a comparison is due (`Database.attributesComparedAt` is unset or
  /// older than ``DocumentSweepPolicy/attributeComparisonInterval``) the pass
  /// lists the documents' ``DocumentSyncSnapshot`` instead of their ids and
  /// also fetches every cached document whose row differs from them
  /// (`Database.documentIDsDiffering`). These are the changes that leave
  /// `modified` alone: a tag, correspondent, document type, storage path or
  /// custom field deleted on the server. The comparison is recorded once the
  /// pass has fetched them all, so a pass that fails compares again. If the
  /// attribute list fails, the pass works from the id list and then throws
  /// that failure.
  ///
  /// - Returns: how many cached rows differed; `0` on a pass that did not
  ///   compare.
  @discardableResult
  func reconcileDocumentIDs(progress: SyncProgressReporter?) async throws -> Int

  /// Changed-metadata delta (R3δ): page forward from the per-server watermark
  /// and write every document that changed or is new, in both offline modes, so
  /// the cache holds the whole library's metadata without re-opening a list.
  ///
  /// Detection is by `modified`, so it only sees what the server timestamps.
  /// Pre-releases of paperless-ngx 3.0.0 from before paperless-ngx#13170 don't
  /// bump `modified` on a version add/delete/label change; on those the delta
  /// stays blind to version-only edits, and the list fill or detail
  /// write-through corrects them instead. 2.x has no versions.
  func reconcileDocumentChanges(progress: SyncProgressReporter?) async throws

  /// Bring what is kept offline up to date: sync every kept saved view
  /// (``syncKeptOfflineView(savedViewID:)``), then fetch the kept documents
  /// whose rows are not cached (after a cache wipe, or a document that was
  /// never fetched), so the lists have rows and the file pass has a
  /// `modified` to download against. A view that fails is recorded and
  /// stepped over.
  ///
  /// Fetch only: whether a kept document still exists is
  /// ``reconcileDocumentIDs(progress:)``'s call, against the server's id set.
  ///
  /// - Returns: how many members joined and rows were fetched, so the caller
  ///   can queue their files.
  @discardableResult
  func reconcileKeptOffline(progress: SyncProgressReporter?) async throws -> Int

  /// Sync one kept saved view from the server's id list: its members become
  /// what the view lists now, its cached list follows, and every kept document
  /// without a row is fetched. What keeping a view does at once, and the
  /// reconcile does for each kept view. A view whose details are not cached is
  /// skipped.
  ///
  /// - Returns: how many members joined and rows were fetched.
  @discardableResult
  func syncKeptOfflineView(savedViewID: UInt) async throws -> Int

  /// The shared database and the active server this repository caches into.
  /// `DocumentStore` reads these to point its `ElementStore` projection at the
  /// same `(database, serverID)` the writes land in, so the live observation
  /// sees them.
  var database: Database { get }
  var serverID: UUID { get }

  /// This server's offline browsing mode (per-server; read live from the
  /// `server` row). The reconcile sweeps and the proactive fill branch on it.
  ///
  /// Stays synchronous: `server` is the one table whose accessors may block
  /// (see the rule in `Database+Connections`), and this is a single-row read of
  /// a handful of rows.
  var offlineBrowsingMode: OfflineBrowsingMode { get }

  /// Called when a cache write fails after the server accepted the mutation
  /// behind it, naming the pass that repairs the cache. The mutation itself
  /// still succeeds. The owning `ServerSession` installs this.
  var onCacheWriteLost: (@MainActor (CacheHeal) -> Void)? { get set }
}

/// The sync pass that brings the cache up to a server-accepted change whose
/// cache write failed.
public enum CacheHeal: Sendable, Equatable {
  /// The element collections and the UI settings singleton: the element sync.
  case elements
  /// Documents and their notes: the reconcile, whose changed-documents delta
  /// refreshes an edit and whose deletion sweep drops a delete.
  case documents
}

extension CachingBackend {
  /// Progress is optional; the sweeps are just as correct unobserved.
  public func syncElements() async throws {
    try await syncElements(progress: nil)
  }

  public func fillLibrary(force: Bool) async throws {
    try await fillLibrary(force: force, progress: nil)
  }

  @discardableResult
  public func fillDocumentDetails() async throws -> DetailFillOutcome {
    try await fillDocumentDetails(progress: nil)
  }

  @discardableResult
  public func fillContents(scope: LibraryFileScope) async throws -> DetailFillOutcome {
    try await fillContents(scope: scope, progress: nil, hasRoom: { true })
  }

  @discardableResult
  public func reconcileDocumentIDs() async throws -> Int {
    try await reconcileDocumentIDs(progress: nil)
  }

  public func reconcileDocumentChanges() async throws {
    try await reconcileDocumentChanges(progress: nil)
  }
}

enum CachingRepositoryError: Error {
  /// A pure cache read found nothing for a non-optional resource. The store's
  /// hydrate path tolerates this (cold cache); `sync` then fills it.
  ///
  /// Reachable, despite a note in the offline-stack inventory (#656 item 11)
  /// suggesting otherwise: `currentUser()`, `uiSettings()` and
  /// `serverConfiguration()` all throw it whenever the `ui_settings` /
  /// `server_configuration` singleton has not been synced yet — the ordinary
  /// first-launch state — and `DocumentStore.fillDocumentQuery` reuses it for
  /// "no caching backend at all". Kept.
  case cacheMiss
}

@MainActor
public final class CachingRepository<Wrapped: Repository>: Repository, CachingBackend {
  /// Module-internal rather than `private` only so
  /// ``DocumentStore/previewRepository(as:)`` can recover the underlying
  /// repository for its preview-only helpers. It stays read-only to everyone
  /// (including this module) by being a `let`.
  let wrapped: Wrapped
  public let database: Database
  public let serverID: UUID

  public var onCacheWriteLost: (@MainActor (CacheHeal) -> Void)?

  /// The in-flight writer of each `QueryKey`'s `query_order` — a fill (page 1
  /// included, not only the background continuation) or the membership sweep's
  /// rewrite. Every writer of a key consults this: a new fill drains the current
  /// owner before touching the key, and the membership sweep steps over a key
  /// that is mid-fill. `KeyOwnership` is main-actor isolated like the rest of
  /// this class, and claiming/releasing never suspends, so two writers cannot
  /// both hold a key.
  private let activeFills = KeyOwnership<QueryKey>()

  /// Keys `fillQuery` has been asked for during this repository's lifetime, most
  /// recent last, capped at ``QueryRetentionPolicy/requestedCap``.
  ///
  /// This is what keeps *the list on screen*. The persistent LRU cannot: it ranks
  /// on `query_meta.filled_at`, which is only stamped when a fill pages a query
  /// to the *end*, so a list the user is looking at right now over a flaky
  /// connection — the case where losing its cached rows is most visible — has no
  /// stamp at all and would sort last. Bounded because a long session must not
  /// grow this without limit, and the most recent entries are the ones that can
  /// still be on screen.
  private var recentlyRequestedKeys: [QueryKey] = []

  private func noteRequested(_ key: QueryKey) {
    recentlyRequestedKeys.removeAll { $0 == key }
    recentlyRequestedKeys.append(key)
    if recentlyRequestedKeys.count > QueryRetentionPolicy.requestedCap {
      recentlyRequestedKeys.removeFirst(
        recentlyRequestedKeys.count - QueryRetentionPolicy.requestedCap)
    }
  }

  public init(wrapping: Wrapped, database: Database, serverID: UUID) {
    wrapped = wrapping
    self.database = database
    self.serverID = serverID
  }

  public var offlineBrowsingMode: OfflineBrowsingMode {
    guard let raw = (try? database.connection(id: serverID))?.offlineBrowsingMode,
      let mode = OfflineBrowsingMode(rawValue: raw)
    else { return .recentlyBrowsed }
    return database.effectiveOfflineBrowsingMode(mode)
  }

  /// Friendly-name + UUID for sync logs (see ``StoredConnection/logLabel``);
  /// falls back to the bare UUID if the connection row can't be read.
  private var serverLogLabel: String {
    guard let record = try? database.connection(id: serverID) else {
      return "[\(serverID.uuidString)]"
    }
    return StoredConnection(record: record).logLabel
  }

  // MARK: - CachingBackend

  public func syncElements(progress: SyncProgressReporter?) async throws {
    // The permission matrix gates the rest, so we don't ask the server for
    // collections the user can't view (doomed 403s). It comes from the cache,
    // which `syncUISettings` — called by the session immediately before this —
    // has just refreshed. When it is unavailable (that fetch failed and nothing
    // was cached), `gate` is nil and we fetch everything, relying on the
    // per-resource 403/401-skip in `syncCollection` as a fallback.
    let gate = try? await database.uiSettings(serverID: serverID)?.permissions
    func canView(_ resource: UserPermissions.Resource) -> Bool {
      gate?.test(.view, for: resource) ?? true
    }

    // Each collection reconciles in its own transaction, and they now run
    // genuinely concurrently rather than serialized behind the main actor.
    // That is the point, and it is safe: no invariant spans two collections,
    // and each `replaceElements` is a whole-set replace for one server.
    //
    // Counted as the group is built, so the total is final before the first
    // completion is awaited. Collections the user can't view are never added,
    // so the bar measures the work actually being done rather than a nominal
    // eight-of-eight that a restricted account can never reach.
    var total = 0
    var completed = 0
    defer { progress?(nil) }
    progress?(SyncActivity(stage: .elementSync))

    try await withThrowingTaskGroup(of: Void.self) { group in
      if canView(.tag) {
        total += 1
        group.addTask { [self] in
          try await syncCollection(TagRecord.self) { try await wrapped.tags() }
        }
      }
      if canView(.correspondent) {
        total += 1
        group.addTask { [self] in
          try await syncCollection(CorrespondentRecord.self) {
            try await wrapped.correspondents()
          }
        }
      }
      if canView(.documentType) {
        total += 1
        group.addTask { [self] in
          try await syncCollection(DocumentTypeRecord.self) {
            try await wrapped.documentTypes()
          }
        }
      }
      if canView(.storagePath) {
        total += 1
        group.addTask { [self] in
          try await syncCollection(StoragePathRecord.self) {
            try await wrapped.storagePaths()
          }
        }
      }
      if canView(.savedView) {
        total += 1
        group.addTask { [self] in
          try await syncCollection(SavedViewRecord.self) {
            let views = try await wrapped.savedViews()
            try await releaseDeletedOfflineViews(views)
            return views
          }
        }
      }
      if canView(.user) {
        total += 1
        group.addTask { [self] in
          try await syncCollection(UserRecord.self) { try await wrapped.users() }
        }
      }
      if canView(.group) {
        total += 1
        group.addTask { [self] in
          try await syncCollection(UserGroupRecord.self) { try await wrapped.groups() }
        }
      }
      if canView(.customField) {
        total += 1
        group.addTask { [self] in
          try await syncCollection(CustomFieldRecord.self) {
            try await wrapped.customFields()
          }
        }
      }
      // Older backends serve the config to any authenticated user, so their
      // matrix doesn't say whether the fetch will succeed.
      if !wrapped.supports(feature: .appConfigViewPermission) || canView(.appConfig) {
        total += 1
        group.addTask { [self] in try await syncServerConfiguration() }
      }

      for try await _ in group {
        completed += 1
        progress?(
          SyncActivity(stage: .elementSync, completed: completed, total: total))
      }
    }
  }

  /// Fill a query's membership + document rows from the list source, which always
  /// carries full object detail (`full_perms`), so every cached row is written at
  /// `.full`. Page 1 is awaited (first window + exact count); the rest pages in
  /// the background. Shared by the interactive on-open path and the proactive
  /// library fill.
  public func fillQuery(
    filter: FilterState, category: TransferCategory, onPage: QueryFillPageReporter?
  ) async throws -> QueryFillHandle {
    let key = QueryKey(serverID: serverID, filter: filter)
    // Pin the key before the first suspension: from here until the sweep next
    // reconsiders it, this key counts as in use even if its fill never lands a
    // single page (offline on open).
    noteRequested(key)

    let pageSize = Endpoint.defaultDocumentPageSize
    let database = database
    let serverID = serverID

    // Page 1 is still awaited by the caller (first window on screen + the exact
    // total for the count pill) but is written from inside the fill's own task,
    // so the key has a single owner from its very first write. Written from the
    // caller's context it was unclaimed until the background task existed, and
    // the membership sweep's whole-key `replaceQueryOrder` could land in that
    // gap — after which the fill appended page 2 onto a different ordering.
    // Detached tasks inherit no task-local, so re-establish the caller's
    // category here rather than reading the (default) ambient one.
    let (firstPage, pageOne) = AsyncThrowingStream<UInt?, any Error>.makeStream()

    // Two fills on one key used to interleave: the newcomer's page-1
    // `replaceAll: true` deletes every `query_order` row for the key, and the
    // older fill then keeps appending from its own position counter, leaving a
    // hole only a later full fill repairs. Neither write errors — the primary
    // key is ON CONFLICT REPLACE and the unique key ON CONFLICT IGNORE — so
    // nothing notices. Routine rather than hypothetical since the foreground
    // library fill started paging `[(nil, .default)] + savedViews`, the very
    // keys an open list is filling.
    //
    // So the fill takes the key over: `takeOver` cancels whatever owns it and
    // awaits it actually stopping (cancellation is cooperative — a fill only
    // checks between pages), *until nobody does*, then registers this fill
    // without suspending in between. Draining just once was not enough: a
    // second fill for the key, waiting on the same owner, resumed after the
    // first had claimed and replaced it without stopping it (#735).
    //
    // If *we* are cancelled while waiting there — the user switched away from
    // this request — `takeOver` throws instead of claiming. That matters here
    // specifically: the fill we would start is one the cancellation handler
    // below stops the moment it exists, so taking the key over would cancel a
    // live sibling fill for nothing and leave the key with no refresh at all.
    let task = try await activeFills.takeOver(key) {
      let source = try wrapped.documents(filter: filter)
      return Task.detached(priority: .utility) {
        try await NetworkTransfer.$category.withValue(category) {
          var position = 0
          let deletions: DocumentDeletionMark
          do {
            // Captured before the request: a mark landing while it is in flight
            // keeps the order stale, and a document deleted meanwhile stays out
            // of every page — the source buffers, so later pages can carry
            // objects from this first response.
            let basis = try await database.queryWriteBasis(
              queryKey: key, serverID: serverID)
            deletions = basis.deletions
            let batch = try await source.fetch(limit: pageSize)
            let total = await source.totalCount
            // Rejected only if a newer rewrite already landed; appending to its
            // order would garble it.
            guard
              try await database.replaceQueryPage(
                queryKey: key, serverID: serverID, documents: batch,
                totalCount: total, basis: basis)
            else { throw CancellationError() }
            position = batch.count
            onPage?(position, total)
            pageOne.yield(total)
            pageOne.finish()
          } catch {
            // Page 1 is the caller's problem, not the background's: offline on
            // open means the list falls back to whatever is already cached. The
            // caller sees it through the stream, so this task ends quietly.
            pageOne.finish(throwing: error)
            return
          }

          // Background-page the rest to disk (append). When this completes the
          // whole view is local; scrolling then needs no network (v1).
          while true {
            // Cancellation ends the fill as an error, not as a quiet `break`.
            // The key is truncated either way, and a silent stop is exactly how
            // a caller came to treat a 250-row order as the whole query.
            try Task.checkCancellation()
            if await source.isExhausted { break }
            let batch = try await source.fetch(limit: pageSize)
            if batch.isEmpty { break }
            // Re-check between the fetch returning and the write. Cancellation is
            // how a newer fill takes the key over, and by now its page-1 replace
            // may already have landed — writing here would graft our stale
            // positions onto its rows.
            try Task.checkCancellation()
            let total = await source.totalCount
            try await database.appendQueryPage(
              queryKey: key, serverID: serverID, documents: batch,
              startPosition: position, totalCount: total,
              deletions: deletions)
            position += batch.count
            onPage?(position, total)
          }

          // Reached the end of the query: the cached order is now its complete
          // membership, and only here is that recorded. Page 1's `replaceAll`
          // cleared the stamp, so anything that stopped us short leaves the key
          // marked incomplete for the next pass to redo.
          //
          // The pages and this stamp are separate transactions, which is safe
          // because `activeFills` makes this fill the key's sole writer for the
          // whole run: another fill drains us first, and the membership sweep
          // steps over an owned key.
          try await database.markQueryFillComplete(queryKey: key, serverID: serverID)
        }
      }
    }

    Task { [weak self] in
      do {
        try await task.value
      } catch is CancellationError {
        // A newer fill drained us, or the view went away. Expected.
      } catch {
        // `fillLibrary` awaits the fill and reports its failure where the user
        // can see it. The interactive path doesn't await the background paging
        // at all, so without this its failures would be entirely silent.
        // Classified rather than a flat `.error`: a list opened offline pages
        // into a dead network, which is routine (see `SyncFailureClass`).
        Logger.sync.log(
          level: SyncFailureClass(error).logLevel(), "Background query fill failed: \(error)")
      }
      // Retract only our own registration: a newer fill may have drained and
      // replaced us while this was waiting.
      self?.activeFills.release(key, ifOwnedBy: task)
    }

    // A cancelled caller takes the whole fill with it — the task is detached,
    // so nothing else would — and still reports the cancellation, as it did
    // when page 1 ran in the caller's own context.
    let total = try await withTaskCancellationHandler {
      var total: UInt?
      for try await value in firstPage { total = value }
      return total
    } onCancel: {
      task.cancel()
    }
    try Task.checkCancellation()
    return QueryFillHandle(queryKey: key, totalCount: total, fillTask: task)
  }

  /// Whether a fill (or the membership sweep's own rewrite) currently owns this
  /// key's `query_order`, or a fill is waiting to take it over.
  private func isFilling(_ key: QueryKey) -> Bool { activeFills.isOwned(key) }

  public func waitForQueryWriters(_ key: QueryKey) async {
    // A fill waiting in `takeOver` counts as a writer, so this does not return
    // between its predecessor stopping and its claim.
    await activeFills.waitUntilFree(key)
  }

  public func fillLibrary(force: Bool, progress: SyncProgressReporter?) async throws {
    // Read the marker before the guard rather than inside it: `||`'s right-hand
    // side is an `@autoclosure`, which cannot be `async`.
    let coverage = try? await database.libraryCoverageAt(serverID: serverID)
    guard force || !LibraryCoverage.isFresh(coverage) else { return }

    // Claim the stage before the saved-view read, so the setup isn't a gap the
    // screen renders as "Idle".
    defer { progress?(nil) }
    progress?(SyncActivity(stage: .libraryFill))

    // Default list first, then every cached saved view (synced by `syncElements`
    // just before this in the foreground trigger). Build the *same* FilterState
    // the UI observes so the filled QueryKeys match its subscriptions. A `nil`
    // name denotes the default list (used to label a failure for the UI).
    let savedViews = try await database.elements(SavedViewRecord.self, serverID: serverID)
    let views: [(name: String?, filter: FilterState)] =
      [(nil, .default)] + savedViews.map { ($0.name, FilterState(savedView: $0)) }

    var succeeded = 0
    // Whether every view that failed did so because the device is offline. A
    // pass like that is the network, not the library, and says so at `.info`.
    var failedOnlyOffline = true
    // The view whose pages may still report. A page's report hops to the main
    // actor, so one can land after its view, or the stage, has ended.
    let reporting = FillReportGate()
    defer { reporting.index = nil }
    Logger.sync.info(
      "Library fill: \(views.count, privacy: .public) view(s) for server \(self.serverLogLabel, privacy: .public)"
    )
    for (index, (name, filter)) in views.enumerated() {
      try Task.checkCancellation()
      // A downgrade mid-fill means the rest of these views are no longer
      // wanted. One connection-row read per view, and there are few views.
      guard offlineBrowsingMode == .entireLibrary else {
        Logger.sync.info("Library fill: mode left Entire library mid-pass; stopping")
        return
      }
      let part = SyncActivity.Part(index: index, count: views.count)
      progress?(SyncActivity(stage: .libraryFill, detail: name, part: part))
      reporting.index = index
      let key = QueryKey(serverID: serverID, filter: filter)
      do {
        // Sequential: let each query's background paging finish before the next,
        // so we never run N concurrent paging chains against the server.
        let handle = try await fillQuery(filter: filter, category: .fill) { position, total in
          Task { @MainActor in
            guard reporting.index == index else { return }
            progress?(
              SyncActivity(
                stage: .libraryFill, detail: name, completed: position,
                total: total.map { Int($0) }, part: part))
          }
        }
        // `fillQuery` pages the rest of the view on a *detached* task, which
        // inherits no cancellation, and awaiting a `Task<Void, Never>` neither
        // throws nor propagates one. Without this bridge the only cancellation
        // this loop can honour is between views — so cancelling mid-view still
        // paged the whole thing, which is exactly what a background time budget
        // or a server switch cannot afford.
        try await withTaskCancellationHandler {
          try await handle.awaitCompletion()
        } onCancel: {
          handle.cancel()
        }
        try Task.checkCancellation()
        // Not just "nothing threw": the stamp is the fill's own word that it
        // paged the query to the end. A truncated order counted as covered
        // would stamp the coverage marker and suppress the retry for a day,
        // leaving the list hard-stopped at whatever page it reached — with the
        // count pill still claiming the server's full total.
        guard
          (try? await database.queryFillCompletedAt(queryKey: key, serverID: serverID))
            ?? nil != nil
        else {
          // A backstop, not the main path: the fill throws on every way of
          // stopping short, so reaching here means the stamp and the outcome
          // disagree. Left as a log rather than a user-facing message — there
          // is nothing to tell the user beyond "it will run again".
          Logger.sync.warning(
            "Library fill: '\(name ?? "default", privacy: .public)' ended incomplete; not counting it as covered"
          )
          failedOnlyOffline = false
          continue
        }
        try? await database.clearQuerySyncError(serverID: serverID, queryKey: key.rawValue)
        succeeded += 1
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // A rejected view (e.g. an advanced full-text query the server won't run)
        // must not block the *whole* library's coverage.
        Logger.sync.log(
          level: SyncFailureClass(error).logLevel(),
          "Library fill: '\(name ?? "default", privacy: .public)' failed (\(error)); skipping")
        if await recordViewFailure(error, key: key, name: name) {
          failedOnlyOffline = false
        }
      }
    }

    // A completed pass, not a flawless one: one permanently failing view would
    // otherwise pin "last full sync" at Never. But a pass where *nothing*
    // succeeded cached nothing, and stamping it would suppress retries for
    // `LibraryCoverage.maxAge` while the screen claims a fresh sync over an
    // empty cache — the ordinary shape of Wi-Fi with the server unreachable,
    // since neither `isExpensive` nor `isConstrained` means reachable.
    guard succeeded > 0 else {
      Logger.sync.log(
        level: failedOnlyOffline ? .info : .error,
        "Library fill: all \(views.count, privacy: .public) views failed; leaving coverage unset")
      return
    }
    try? await database.setLibraryCoverageAt(Date(), serverID: serverID)
  }

  public func seedLibrary(progress: SyncProgressReporter?) async throws {
    // It would page the whole library again at every launch.
    guard !database.keepsCacheInMemory else { return }
    let key = QueryKey(serverID: serverID, filter: .default)
    guard try await database.queryFillCompletedAt(queryKey: key, serverID: serverID) == nil
    else { return }

    defer { progress?(nil) }
    progress?(SyncActivity(stage: .libraryFill))
    Logger.sync.info(
      "Library seed: paging the default list for server \(self.serverLogLabel, privacy: .public)")
    // A page's report hops to the main actor and can land after the stage ended.
    let reporting = FillReportGate()
    reporting.index = 0
    defer { reporting.index = nil }
    let handle = try await fillQuery(filter: .default, category: .fill) { position, total in
      Task { @MainActor in
        guard reporting.index == 0 else { return }
        progress?(
          SyncActivity(
            stage: .libraryFill, completed: position, total: total.map { Int($0) }))
      }
    }
    // The paging runs on a detached task; see `fillLibrary`.
    try await withTaskCancellationHandler {
      try await handle.awaitCompletion()
    } onCancel: {
      handle.cancel()
    }
    try Task.checkCancellation()
  }

  @discardableResult
  public func fillDocumentDetails(progress: SyncProgressReporter?) async throws
    -> DetailFillOutcome
  {
    // Before the seed and the two "what's missing" reads: they're quick, but a
    // gap here shows up as the activity flicking back to "Idle".
    progress?(SyncActivity(stage: .detailFill))

    // Free step: every zero-note document gets an empty notes row from the list
    // payload's count — no request — so it renders "no notes" offline and drops
    // out of the fetch set below.
    let seeded = (try? await database.seedEmptyNotesForZeroCountDocuments(serverID: serverID)) ?? 0

    // Then fetch only what's genuinely missing. One failure (or going offline
    // mid-pass) doesn't abort the rest; whatever failed is still missing, so
    // the next pass tries it again.
    var fetchedMetadata = 0
    var fetchedNotes = 0
    var failure: (any Error)?
    var failed = 0
    // Coalesced to the screen's cadence: a per-document report repaints the
    // Offline & Sync screen dozens of times a second on a fast link. Dropped
    // before the stage retires, so a trailing report can't bring it back.
    let reports = UpdateThrottle()
    defer {
      reports.cancel()
      progress?(nil)
    }

    // Notes are a separate resource with their own permission. Without this the
    // fill asks for every noted document's `/notes/` and takes a 403 each time —
    // one doomed request per document, on every foreground, forever. `nil` (no
    // cached matrix yet) stays optimistic, matching `syncElements`.
    let permissions = try? await database.uiSettings(serverID: serverID)?.permissions
    let canViewNotes = permissions?.test(.view, for: .note) ?? true

    try await NetworkTransfer.$category.withValue(.fill) {
      // These throw: an empty list read as "nothing missing" would clear the
      // detail fill's sync error.
      let missingMetadata = try await database.documentIDsNeedingFileMetadataFetch(
        serverID: serverID)
      let needsNotes =
        canViewNotes ? try await database.documentIDsNeedingNotesFetch(serverID: serverID) : []

      // The pass is uncapped: a first cold fill of a large library is meant to
      // run to completion, and the Offline & Sync screen reports it rather than
      // a per-pass budget hiding how much is left. Cancellation (backgrounding,
      // a server switch) is what stops it early, and the work is driven off
      // what's still missing, so the next pass resumes.
      let total = missingMetadata.count + needsNotes.count
      var done = 0
      progress?(SyncActivity(stage: .detailFill, completed: 0, total: total))

      // The final count goes out at once, so the screen doesn't sit one
      // document short of "done".
      @MainActor func reportThrottled() {
        let activity = SyncActivity(stage: .detailFill, completed: done, total: total)
        guard done < total else {
          reports.cancel()
          progress?(activity)
          return
        }
        reports.run { progress?(activity) }
      }

      @MainActor func absorb(_ error: any Error) {
        failed += 1
        failure = SyncFailureClass.firstSurfaced(failure, error)
      }

      let work = missingMetadata.map(DetailFetch.metadata) + needsNotes.map(DetailFetch.notes)
      try await withThrowingTaskGroup(of: (DetailFetch, (any Error)?).self) { group in
        var queued = 0
        while true {
          try Task.checkCancellation()
          while queued < work.count, queued - done < DetailFillPolicy.concurrency {
            let fetch = work[queued]
            queued += 1
            group.addTask { (fetch, await self.fetchDetail(fetch)) }
          }
          guard let (fetch, error) = try await group.next() else { return }
          if let error {
            absorb(error)
          } else if case .metadata = fetch {
            fetchedMetadata += 1
          } else {
            fetchedNotes += 1
          }
          done += 1
          reportThrottled()
        }
      }
    }

    Logger.sync.info(
      "Detail fill: seeded \(seeded, privacy: .public) empty-notes rows, fetched \(fetchedNotes, privacy: .public) notes, \(fetchedMetadata, privacy: .public) metadata, \(failed, privacy: .public) failed"
    )
    return DetailFillOutcome(failure: failure, failed: failed)
  }

  @discardableResult
  public func fillContents(
    scope: LibraryFileScope, progress: SyncProgressReporter?, hasRoom: @MainActor () -> Bool
  ) async throws -> DetailFillOutcome {
    progress?(SyncActivity(stage: .contentFill))
    defer { progress?(nil) }

    let total = try await database.countDocumentsNeedingContent(
      serverID: serverID, scope: scope)
    var done = 0
    var received = 0
    var failure: (any Error)?
    var failed = 0
    var lowStorage = false
    // Walks down by id, so a document whose text didn't come back fresh
    // (deleted, or edited since its row was cached) is not asked for again.
    var below: UInt?
    while true {
      try Task.checkCancellation()
      progress?(SyncActivity(stage: .contentFill, completed: done, total: total))
      let ids = try await database.documentsNeedingContent(
        serverID: serverID, scope: scope, below: below, limit: ContentFillPolicy.batchSize
      ).map(\.documentID)
      guard let last = ids.last else { break }
      // Texts are pinned, so eviction can't make room for them later.
      guard hasRoom() else {
        lowStorage = true
        break
      }
      below = last
      do {
        received += try await NetworkTransfer.$category.withValue(.fill) {
          try await wrapped.fetchContents(ids: ids).count
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        failed += ids.count
        failure = SyncFailureClass.firstSurfaced(failure, error)
      }
      done += ids.count
    }
    Logger.sync.info(
      "Content fill: \(received, privacy: .public) of \(done, privacy: .public) texts received, \(failed, privacy: .public) failed"
    )
    return DetailFillOutcome(failure: failure, failed: failed, lowStorage: lowStorage)
  }

  /// Record a saved view's failure for the Offline & Sync screen, unless the
  /// device is offline: that says nothing about the view. An error the view
  /// already has stays until it next syncs. Returns whether it was recorded.
  @discardableResult
  private func recordViewFailure(_ error: any Error, key: QueryKey, name: String?) async -> Bool {
    guard SyncFailureClass(error) != .offline else { return false }
    try? await database.recordQuerySyncError(
      serverID: serverID, queryKey: key.rawValue, savedViewName: name,
      message: Self.syncFailureMessage(error))
    return true
  }

  /// A short, user-facing reason for a failed view sync — prefers the server's
  /// own message (carried in `RequestError`) over a generic description.
  private static func syncFailureMessage(_ error: Error) -> String {
    (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
  }

  private func syncCollection<R: ElementRecord>(
    _ type: R.Type, _ fetch: () async throws -> [R.Domain]
  ) async throws {
    do {
      let domains = try await fetch()
      try await database.replaceElements(domains, of: type, serverID: serverID)
    } catch let error where Self.isSkippable(error) {
      // Routine (see `SyncFailureClass`): a collection this user may not see.
      // Anything else propagates and fails the element phase, which
      // `ServerSession` logs and records at the level the rule gives it.
      Logger.sync.info(
        "Skipping \(R.databaseTableName, privacy: .public) sync: \(error)")
    }
  }

  /// Fetch the UI settings singleton and write it through to the cache.
  ///
  /// Throws without logging: the session records and logs the failure at
  /// `.uiSettings`. Not fatal — `syncElements` carries on from the last cached
  /// permission matrix.
  public func syncUISettings() async throws {
    let settings = try await wrapped.uiSettings()
    try await database.setUISettings(settings, serverID: serverID)
  }

  private func syncServerConfiguration() async throws {
    do {
      let config = try await wrapped.serverConfiguration()
      try await database.setServerConfiguration(config, serverID: serverID)
    } catch let error where Self.isSkippable(error) {
      // Routine, as in `syncCollection`.
      Logger.sync.info("Skipping serverConfiguration sync: \(error)")
    }
  }

  /// 401 already flips needs-auth via the wrapped decorator; 403 means the user
  /// lacks permission for that one resource. Neither should fail the whole sync.
  ///
  /// Takes `any Error` because a 403 arrives as one of two unrelated types: the
  /// singleton fetches surface `RequestError.forbidden`, while every paginated
  /// collection goes through `PageCursor`, which reports it as
  /// `ResourceForbidden<Element>`. Both must be skippable, or one forbidden
  /// collection takes the whole sync task group down with it.
  private static func isSkippable(_ error: any Error) -> Bool {
    if error is any ResourceForbiddenError { return true }
    return switch error as? RequestError {
    case .forbidden, .unauthorized: true
    default: false
    }
  }

  /// Whether a failed detail fetch may fall back to the offline cache.
  ///
  /// A transport failure means we never got an answer, so the last-known row is
  /// the best one available. A 403/401 *is* the answer: the user may no longer
  /// see this document, and serving the cached title, notes and PDF would hide a
  /// revoked permission behind what looks like an outage. Same predicate as the
  /// sync skip — there a permission failure is tolerated because the rest of the
  /// sync stays valid, here it must propagate because it answers the only
  /// question asked. (404 never reaches this: `ApiRepository.get` maps it to
  /// `nil`, handled on the success path.)
  private static func mayServeCache(after error: any Error) -> Bool {
    !isSkippable(error)
  }

  // MARK: - Write-through shield

  /// Run a cache write that follows an *already committed* remote mutation, on
  /// a task of its own so the caller's cancellation cannot abandon it.
  ///
  /// The mutation methods here are pessimistic: they forward to the server and
  /// write through only once it has accepted the change. The blocking accessors
  /// these replaced always ran to completion, and that is what the pattern
  /// silently depended on. The `async` accessors are cancellation-aware — GRDB
  /// throws `CancellationError` if the task is cancelled before the access
  /// starts, and interrupts one already running — which is right for a sweep
  /// and wrong here: a caller cancelled in the window between the two (a
  /// dismissed sheet, a view that went away, a server switch) would leave the
  /// server changed and the cache holding the old value, with nothing scheduled
  /// to reconcile the two. A delete is the worst case — the row stays cached,
  /// keeps appearing in lists and is served offline as though it still existed,
  /// until the next `reconcileDocumentIDs` happens to notice.
  ///
  /// An unstructured `Task` inherits actor isolation but *not* cancellation, so
  /// the write runs to completion, and this returns only once it has.
  ///
  /// A write that fails (the database busy past its timeout, a full disk) is
  /// logged and reported through ``onCacheWriteLost`` with `heal`, and not
  /// thrown: the server has the change, so reporting the mutation as failed
  /// would invite a retry that re-sends it, or, for a delete, fails because the
  /// object is gone. The cache keeps its old value until the heal pass lands.
  ///
  /// Only for writes behind a committed remote mutation. Reads and sweep writes
  /// stay cancellable: stopping those loses work, not consistency.
  private func commitCache(
    _ operation: String, heal: CacheHeal,
    _ body: @escaping @Sendable () async throws -> Void
  ) async {
    do {
      try await Task { try await body() }.value
    } catch {
      Logger.shared.error(
        "Cache write '\(operation, privacy: .public)' failed after the server accepted the change; healing \(String(describing: heal), privacy: .public): \(error)"
      )
      onCacheWriteLost?(heal)
    }
  }

  // MARK: - Element reads (cache)

  public func tags() async throws -> [Tag] {
    try await database.elements(TagRecord.self, serverID: serverID)
  }

  public func correspondents() async throws -> [Correspondent] {
    try await database.elements(CorrespondentRecord.self, serverID: serverID)
  }

  public func documentTypes() async throws -> [DocumentType] {
    try await database.elements(DocumentTypeRecord.self, serverID: serverID)
  }

  public func storagePaths() async throws -> [StoragePath] {
    try await database.elements(StoragePathRecord.self, serverID: serverID)
  }

  public func savedViews() async throws -> [SavedView] {
    try await database.elements(SavedViewRecord.self, serverID: serverID)
  }

  public func users() async throws -> [User] {
    try await database.elements(UserRecord.self, serverID: serverID)
  }

  public func groups() async throws -> [UserGroup] {
    try await database.elements(UserGroupRecord.self, serverID: serverID)
  }

  public func customFields() async throws -> [CustomField] {
    try await database.elements(CustomFieldRecord.self, serverID: serverID)
  }

  public func currentUser() async throws -> User {
    guard let user = try await database.uiSettings(serverID: serverID)?.user else {
      throw CachingRepositoryError.cacheMiss
    }
    return user
  }

  public func uiSettings() async throws -> UISettings {
    guard let settings = try await database.uiSettings(serverID: serverID) else {
      throw CachingRepositoryError.cacheMiss
    }
    return settings
  }

  public func serverConfiguration() async throws -> ServerConfiguration {
    guard let config = try await database.serverConfiguration(serverID: serverID) else {
      throw CachingRepositoryError.cacheMiss
    }
    return config
  }

  // MARK: - Single-element getters (cache-first + network fallback + write-through)

  public func tag(id: UInt) async throws -> Tag? {
    if let cached = try await database.element(TagRecord.self, serverID: serverID, id: id) {
      return cached
    }
    guard let fetched = try await wrapped.tag(id: id) else { return nil }
    try await database.upsertElement(fetched, of: TagRecord.self, serverID: serverID)
    return fetched
  }

  public func correspondent(id: UInt) async throws -> Correspondent? {
    if let cached = try await database.element(CorrespondentRecord.self, serverID: serverID, id: id)
    {
      return cached
    }
    guard let fetched = try await wrapped.correspondent(id: id) else { return nil }
    try await database.upsertElement(fetched, of: CorrespondentRecord.self, serverID: serverID)
    return fetched
  }

  public func documentType(id: UInt) async throws -> DocumentType? {
    if let cached = try await database.element(DocumentTypeRecord.self, serverID: serverID, id: id)
    {
      return cached
    }
    guard let fetched = try await wrapped.documentType(id: id) else { return nil }
    try await database.upsertElement(fetched, of: DocumentTypeRecord.self, serverID: serverID)
    return fetched
  }

  // MARK: - Element mutations (pessimistic: forward + write-through)

  public func create(tag: ProtoTag) async throws -> Tag {
    let created = try await wrapped.create(tag: tag)
    await commitCache("create(tag:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(created, of: TagRecord.self, serverID: serverID)
    }
    return created
  }

  public func update(tag: Tag) async throws -> Tag {
    let updated = try await wrapped.update(tag: tag)
    await commitCache("update(tag:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(updated, of: TagRecord.self, serverID: serverID)
    }
    return updated
  }

  public func delete(tag: Tag) async throws {
    try await wrapped.delete(tag: tag)
    await commitCache("delete(tag:)", heal: .elements) { [database, serverID, id = tag.id] in
      try await database.deleteElement(TagRecord.self, serverID: serverID, id: id)
    }
  }

  public func create(correspondent: ProtoCorrespondent) async throws -> Correspondent {
    let created = try await wrapped.create(correspondent: correspondent)
    await commitCache("create(correspondent:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(created, of: CorrespondentRecord.self, serverID: serverID)
    }
    return created
  }

  public func update(correspondent: Correspondent) async throws -> Correspondent {
    let updated = try await wrapped.update(correspondent: correspondent)
    await commitCache("update(correspondent:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(updated, of: CorrespondentRecord.self, serverID: serverID)
    }
    return updated
  }

  public func delete(correspondent: Correspondent) async throws {
    try await wrapped.delete(correspondent: correspondent)
    await commitCache("delete(correspondent:)", heal: .elements) {
      [database, serverID, id = correspondent.id] in
      try await database.deleteElement(CorrespondentRecord.self, serverID: serverID, id: id)
    }
  }

  public func create(documentType: ProtoDocumentType) async throws -> DocumentType {
    let created = try await wrapped.create(documentType: documentType)
    await commitCache("create(documentType:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(created, of: DocumentTypeRecord.self, serverID: serverID)
    }
    return created
  }

  public func update(documentType: DocumentType) async throws -> DocumentType {
    let updated = try await wrapped.update(documentType: documentType)
    await commitCache("update(documentType:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(updated, of: DocumentTypeRecord.self, serverID: serverID)
    }
    return updated
  }

  public func delete(documentType: DocumentType) async throws {
    try await wrapped.delete(documentType: documentType)
    await commitCache("delete(documentType:)", heal: .elements) {
      [database, serverID, id = documentType.id] in
      try await database.deleteElement(DocumentTypeRecord.self, serverID: serverID, id: id)
    }
  }

  public func create(storagePath: ProtoStoragePath) async throws -> StoragePath {
    let created = try await wrapped.create(storagePath: storagePath)
    await commitCache("create(storagePath:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(created, of: StoragePathRecord.self, serverID: serverID)
    }
    return created
  }

  public func update(storagePath: StoragePath) async throws -> StoragePath {
    let updated = try await wrapped.update(storagePath: storagePath)
    await commitCache("update(storagePath:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(updated, of: StoragePathRecord.self, serverID: serverID)
    }
    return updated
  }

  public func delete(storagePath: StoragePath) async throws {
    try await wrapped.delete(storagePath: storagePath)
    await commitCache("delete(storagePath:)", heal: .elements) {
      [database, serverID, id = storagePath.id] in
      try await database.deleteElement(StoragePathRecord.self, serverID: serverID, id: id)
    }
  }

  public func create(customField: ProtoCustomField) async throws -> CustomField {
    let created = try await wrapped.create(customField: customField)
    await commitCache("create(customField:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(created, of: CustomFieldRecord.self, serverID: serverID)
    }
    return created
  }

  public func update(customField: CustomField) async throws -> CustomField {
    // Read before the request: by the time it returns, a sync may have brought in
    // options this save didn't remove. Failing to read it only leaves the documents'
    // values as they are.
    let previous = try? await database.element(
      CustomFieldRecord.self, serverID: serverID, id: customField.id)
    let updated = try await wrapped.update(customField: customField)
    await commitCache("update(customField:)", heal: .elements) { [database, serverID] in
      try await database.saveCustomField(updated, previous: previous, serverID: serverID)
    }
    return updated
  }

  public func delete(customField: CustomField) async throws {
    try await wrapped.delete(customField: customField)
    await commitCache("delete(customField:)", heal: .elements) {
      [database, serverID, id = customField.id] in
      try await database.deleteCustomField(id: id, serverID: serverID)
    }
  }

  public func create(savedView: ProtoSavedView) async throws -> SavedView {
    let created = try await wrapped.create(savedView: savedView)
    await commitCache("create(savedView:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(created, of: SavedViewRecord.self, serverID: serverID)
    }
    return created
  }

  public func update(savedView: SavedView) async throws -> SavedView {
    let updated = try await wrapped.update(savedView: savedView)
    await commitCache("update(savedView:)", heal: .elements) { [database, serverID] in
      try await database.upsertElement(updated, of: SavedViewRecord.self, serverID: serverID)
    }
    return updated
  }

  public func delete(savedView: SavedView) async throws {
    try await wrapped.delete(savedView: savedView)
    await commitCache("delete(savedView:)", heal: .elements) {
      [database, serverID, id = savedView.id] in
      try await database.deleteElement(SavedViewRecord.self, serverID: serverID, id: id)
      try await database.releaseOfflineView(serverID: serverID, savedViewID: id)
    }
  }

  /// Stop keeping the kept views the server no longer has. `views` is its
  /// complete list.
  private func releaseDeletedOfflineViews(_ views: [SavedView]) async throws {
    let released = try await database.releaseDeletedOfflineViews(
      serverID: serverID, existing: Set(views.map(\.id)))
    if !released.isEmpty {
      Logger.sync.info(
        "Released \(released.count, privacy: .public) kept saved view(s) the server no longer has")
    }
  }

  // MARK: - Documents (pessimistic write-through + cache fallback)

  public func update(
    document: Document, changing fields: Set<WritableDocumentField>, removingInboxTags: Bool
  ) async throws -> Document {
    let updated = try await wrapped.update(
      document: document, changing: fields, removingInboxTags: removingInboxTags)
    await writeThrough(updated, "update(document:changing:removingInboxTags:)")
    return updated
  }

  public func removeInboxTags(documentID: UInt) async throws -> Document {
    let updated = try await wrapped.removeInboxTags(documentID: documentID)
    await writeThrough(updated, "removeInboxTags(documentID:)")
    return updated
  }

  private func writeThrough(_ updated: Document, _ operation: String) async {
    // Write the confirmed object through; the join observation repaints the row
    // in place. The request asks for `full_perms` (see ApiRepository) so the
    // response carries permissions/custom fields — a `.full` write replaces the
    // row completely without dropping them. Ordering under the active sort isn't
    // recomputed offline — mark affected queries stale.
    //
    // Both writes are shielded together: the stale-marking is what tells the
    // list its cached ordering no longer reflects the edit, so landing the row
    // without it is its own kind of divergence. Two transactions rather than
    // one, and deliberately so: anything that can land between them either
    // rebuilds the affected key's order (a fill page, which clears the flag it
    // has just earned the right to clear) or removes the document from it (a
    // delete reconcile, after which there is nothing left to mark). Neither
    // leaves a wrong state behind.
    await commitCache(operation, heal: .documents) { [database, serverID] in
      try await database.upsertDocument(updated, serverID: serverID)
      try await database.markQueriesOrderStale(containing: updated.id, serverID: serverID)
    }
  }

  public func delete(document: Document) async throws {
    try await wrapped.delete(document: document)
    // Explicitly prunes every cached query_order referencing it too — no FK
    // cascade does this (dropped in migration V6).
    await commitCache("delete(document:)", heal: .documents) {
      [database, serverID, id = document.id] in
      try await database.deleteDocuments(serverID: serverID, removedIDs: [id])
    }
  }

  public func create(document: ProtoDocument, file: URL, filename: String) async throws {
    try await wrapped.create(document: document, file: file, filename: filename)
  }

  public func upload(
    document: ProtoDocument, file: URL, filename: String,
    progress: (@Sendable (Int64, Int64) -> Void)?
  ) async throws -> UUID? {
    try await wrapped.upload(
      document: document, file: file, filename: filename, progress: progress)
  }

  public func uploadRequest(
    document: ProtoDocument, file: URL, filename: String, body: URL
  ) async throws -> URLRequest? {
    try await wrapped.uploadRequest(document: document, file: file, filename: filename, body: body)
  }

  public func documentID(checksum: String) async throws -> UInt? {
    try await wrapped.documentID(checksum: checksum)
  }

  public func document(id: UInt) async throws -> Document? {
    do {
      guard let fetched = try await wrapped.document(id: id) else {
        // A 404 on a single document is not proof it was deleted: an unhealthy
        // or misrouted backend 404s documents that still exist, and evicting the
        // row would take its list membership with it, making an opened document
        // vanish. `reconcileDocumentIDs` decides deletions against the
        // server's authoritative id set; here we serve the cached row.
        if let cached = try await database.document(serverID: serverID, id: id) {
          Logger.shared.info(
            "document(id:) fetch returned nil (404?); serving cached instead of deleting")
          return cached
        }
        return nil
      }
      // A full-detail fetch — upgrade the row to Tier-2.
      try await database.upsertDocument(fetched, serverID: serverID)
      return fetched
    } catch let error where Self.mayServeCache(after: error) {
      // Offline/transient: serve the last-known cached row (Tier-1 or Tier-2)
      // rather than failing the open. Mirrors the element offline-first policy.
      // A permission failure isn't caught here at all, so it propagates.
      if let cached = try await database.document(serverID: serverID, id: id) {
        Logger.shared.log(
          level: SyncFailureClass(error).readFallbackLogLevel,
          "document(id:) network failed (\(error)); serving cached")
        return cached
      }
      throw error
    }
  }

  public func documents(ids: [UInt]) async throws -> [Document] {
    // Before the request: a document deleted in the app while it is in flight
    // is left out of the write rather than brought back by the response.
    let deletions = database.documentDeletionMark()
    let fetched = try await wrapped.documents(ids: ids)
    try await database.upsertDocuments(fetched, serverID: serverID, deletions: deletions)
    return fetched
  }

  public func fetchContents(ids: [UInt]) async throws -> Set<UInt> {
    try await wrapped.fetchContents(ids: ids)
  }

  public func document(asn: UInt) async throws -> Document? {
    do {
      guard let fetched = try await wrapped.document(asn: asn) else { return nil }
      try await database.upsertDocument(fetched, serverID: serverID)
      return fetched
    } catch let error where Self.mayServeCache(after: error) {
      if let cached = try await database.document(serverID: serverID, asn: asn) {
        Logger.shared.log(
          level: SyncFailureClass(error).readFallbackLogLevel,
          "document(asn:) network failed (\(error)); serving cached")
        return cached
      }
      throw error
    }
  }

  public func documents(filter: FilterState) throws -> Wrapped.Documents {
    try wrapped.documents(filter: filter)
  }

  public func documents(modifiedAfter instant: Date) throws -> Wrapped.Documents {
    try wrapped.documents(modifiedAfter: instant)
  }

  public func documentIDs(filter: FilterState) async throws -> [UInt] {
    try await wrapped.documentIDs(filter: filter)
  }

  public func orderedDocumentIDs(filter: FilterState) async throws -> [UInt] {
    try await wrapped.orderedDocumentIDs(filter: filter)
  }

  public func documentSyncSnapshots(filter: FilterState) async throws -> [DocumentSyncSnapshot] {
    try await wrapped.documentSyncSnapshots(filter: filter)
  }

  @discardableResult
  public func reconcileDocumentIDs(progress: SyncProgressReporter?) async throws -> Int {
    let rowIDs = try await database.allDocumentIDs(serverID: serverID)
    // The kept documents too: one may have no row yet, and a kept document
    // deleted on the server must leave the membership by the same rule.
    let localIDs = rowIDs.union(try await database.keptOfflineIDs(serverID: serverID))
    // Until the seed has paged the default list to its end, a listed document
    // without a row is one the seed has yet to fetch.
    let seedKey = QueryKey(serverID: serverID, filter: .default)
    let seeded =
      try await database.queryFillCompletedAt(queryKey: seedKey, serverID: serverID) != nil
    // Nothing cached and the seed still to run: nothing to reconcile. An empty
    // cache after the seed is swept, since neither the seed nor the delta
    // fetches a document listed from then on.
    guard seeded || !localIDs.isEmpty else { return 0 }

    // The unfiltered list is every live document of the server. A pass that
    // compares takes the ids from the attributes it lists.
    let comparedAt = Date()
    let lastCompared = try await database.attributesComparedAt(serverID: serverID)
    // A stamp from the future (the clock was set back) counts as due.
    // Not with the cache in memory: the stamp goes with it, so every launch
    // would list the whole library.
    let compares =
      !database.keepsCacheInMemory
      && (lastCompared.map {
        !(0..<DocumentSweepPolicy.attributeComparisonInterval).contains(
          comparedAt.timeIntervalSince($0))
      } ?? true)
    var listed: [DocumentSyncSnapshot]?
    // A server that cannot answer the comparison's list still gets the id
    // sweep. The failure is thrown once that is done.
    var comparisonFailure: (any Error)?
    if compares {
      do {
        listed = try await wrapped.documentSyncSnapshots(filter: .empty)
      } catch let error where !error.isCancellationError {
        comparisonFailure = error
      }
    }
    let serverIDs =
      if let listed { Set(listed.map(\.id)) } else {
        Set(try await wrapped.documentIDs(filter: .empty))
      }
    let removed = try await confirmRemoved(localIDs.subtracting(serverIDs))
    if !removed.isEmpty {
      Logger.sync.info(
        "Reconcile: dropping \(removed.count, privacy: .public) remotely-deleted documents")
      try await database.deleteDocuments(serverID: serverID, removedIDs: Array(removed))
    }

    var differing: [UInt] = []
    if let listed {
      // A row written since the list was fetched may show as different, and
      // is then fetched again.
      differing = Set(try await database.documentIDsDiffering(from: listed, serverID: serverID))
        .sorted()
      // Zero included: a count that stays above zero on an idle server means
      // the comparison reports a difference a fetch cannot remove.
      Logger.sync.info(
        "Reconcile: \(differing.count, privacy: .public) of \(rowIDs.count, privacy: .public) cached documents differ from the server's attributes"
      )
    }

    var unknown: [UInt] = []
    let missing = serverIDs.subtracting(rowIDs)
    if seeded, !missing.isEmpty {
      // A kept document without a row is left to `reconcileKeptOffline`, which
      // reports the fetch so the reconcile queues its files.
      let keptWithoutRow = try await database.keptOfflineIDsMissingRows(serverID: serverID)
      unknown = missing.subtracting(keptWithoutRow).sorted()
    }
    if !unknown.isEmpty {
      Logger.sync.info(
        "Reconcile: fetching \(unknown.count, privacy: .public) listed documents without a row")
    }

    if !unknown.isEmpty || !differing.isEmpty {
      // The delta baselines from the newest cached `modified`. Baselined after
      // this fetch, a row fetched here could put the baseline above an edit to
      // an older cached row, which the delta would then never apply.
      if try await deltaWatermark() == nil {
        _ = try await establishDeltaBaseline()
      }
      // Separately, the unknown ones first: a differing row that fails to
      // write must not keep them out.
      _ = try await fetchRows(ids: unknown, progress: progress)
      _ = try await fetchRows(ids: differing, progress: progress)
    }
    if let comparisonFailure { throw comparisonFailure }
    if compares {
      try await database.setAttributesComparedAt(comparedAt, serverID: serverID)
    }
    return differing.count
  }

  /// Fetch `ids` in requests of 100, writing the rows through. A document
  /// deleted since `ids` was read is absent from the answer, not an error.
  ///
  /// - Returns: how many documents the server returned.
  private func fetchRows(ids: [UInt], progress: SyncProgressReporter? = nil) async throws -> Int {
    defer { progress?(nil) }
    var fetched = 0
    var start = ids.startIndex
    while start < ids.endIndex {
      try Task.checkCancellation()
      progress?(SyncActivity(stage: .reconcile, completed: start, total: ids.count))
      let end = min(start + 100, ids.endIndex)
      fetched += try await documents(ids: Array(ids[start..<end])).count
      start = end
    }
    return fetched
  }

  /// The `candidates` the server does not return when asked for them by id.
  ///
  /// The id list is paged by offset, so a document deleted on the server
  /// between two pages shifts the later ones by one and leaves a live document
  /// out of the list. Deleting on the list alone would take that document's
  /// row and its keep-offline record. The answers are not written to the rows.
  private func confirmRemoved(_ candidates: Set<UInt>) async throws -> Set<UInt> {
    var removed = candidates
    let ids = Array(candidates)
    var start = ids.startIndex
    while start < ids.endIndex {
      try Task.checkCancellation()
      let end = min(start + 100, ids.endIndex)
      removed.subtract(try await wrapped.documents(ids: Array(ids[start..<end])).map(\.id))
      start = end
    }
    // The last request may have answered after the task was cancelled.
    try Task.checkCancellation()
    return removed
  }

  public func reconcileDocumentChanges(progress: SyncProgressReporter?) async throws {
    // Every changed or new document is kept, whatever the offline mode: the
    // mode governs files, not metadata. Nothing cached ⇒ a list fill seeds
    // first, and the delta baselines from what it cached.
    guard try await database.documentCount(serverID: serverID) > 0 else { return }

    let watermark: Date
    if let stored = try await deltaWatermark() {
      watermark = stored
    } else if let baseline = try await establishDeltaBaseline() {
      watermark = baseline
    } else {
      return
    }

    // Oldest-first from the watermark, committing the cursor per page, so an
    // interrupted pass resumes. A newest-first walk can't: a high-water mark
    // only moves up, so once it passes an unapplied change that change is
    // unreachable forever.
    //
    // Uncapped, because a per-pass budget counted *applied* documents — which
    // barely bounds anything under `.recentlyBrowsed`, and under
    // `.entireLibrary` a run of documents sharing one `modified` (one bulk
    // server-side UPDATE) could exhaust it without moving the cursor at all.
    //
    // The source may start before the watermark; the cursor check below drops
    // those rows.
    let source = try wrapped.documents(modifiedAfter: watermark)
    // Before the first request (the source pages lazily): a document deleted
    // while the delta pages is left out rather than written back.
    let deletions = database.documentDeletionMark()

    var cursor = watermark
    var applied = 0
    var seen = 0
    defer { progress?(nil) }
    while true {
      // Per page, so a pass that is cancelled — or killed on a background time
      // budget — stops here with the cursor committed rather than mid-write.
      try Task.checkCancellation()
      let batch = try await source.fetch(limit: Endpoint.defaultDocumentPageSize)
      if batch.isEmpty { break }
      seen += batch.count
      let total = await source.totalCount
      progress?(
        SyncActivity(
          stage: .reconcile, completed: seen, total: total.map { Int($0) }))

      var changed: [Document] = []
      for document in batch {
        guard let modified = document.modified else { continue }
        // Strict `<` so documents sharing the cursor's exact timestamp are
        // re-applied rather than dropped; the upsert is a straight replace, so
        // repeating one costs nothing.
        if modified < cursor { continue }
        changed.append(document)
        if modified > cursor { cursor = modified }
      }

      if !changed.isEmpty {
        Logger.sync.info(
          "Reconcile: refreshing \(changed.count, privacy: .public) changed documents")
        // Note edits bump `modified`, so a changed doc's cached notes may be
        // stale. Dropping them is cheap and local — the upsert refreshes each
        // doc's `notesCount`, so the next `fillDocumentDetails` re-seeds an
        // empty row for free when the count is 0, or re-fetches when it's > 0.
        // We can't tell a note change from any other field change, so this may
        // re-fetch a few docs whose notes didn't actually change.
        //
        // One transaction: a `createNote` / `deleteNote` write-through landing
        // between an upsert and a separate invalidation would be deleted by it,
        // and under *Recently browsed* nothing repairs that until the document
        // is fetched online again. The same write marks the lists a changed
        // document may have moved in.
        let marked = try await database.applyChangedDocuments(
          changed, serverID: serverID, deletions: deletions)
        if marked > 0 {
          Logger.sync.info(
            "Reconcile: \(marked, privacy: .public) cached list(s) may be out of order")
        }
        applied += changed.count
      }
      // Commit the cursor per page rather than once at the end — this is what
      // makes an interrupted pass resume instead of restart. A separate
      // transaction from the page's write, and harmlessly so: losing it only
      // re-applies the page next time, and the upsert is a straight replace.
      if cursor > watermark {
        try await setDeltaWatermark(cursor)
      }
      if await source.isExhausted { break }
    }
  }

  public func reconcileKeptOffline(progress: SyncProgressReporter?) async throws -> Int {
    var changes = 0
    let savedViews = Dictionary(
      try await database.elements(SavedViewRecord.self, serverID: serverID).map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first })
    let keptViews = try await database.keptOfflineViews(serverID: serverID)
    for (index, kept) in keptViews.enumerated() {
      try Task.checkCancellation()
      guard let view = savedViews[kept.savedViewID] else { continue }
      progress?(
        SyncActivity(
          stage: .reconcile, detail: view.name,
          part: SyncActivity.Part(index: index, count: keptViews.count)))
      let key = QueryKey(serverID: serverID, filter: FilterState(savedView: view))
      do {
        changes += try await syncKeptOfflineView(view)
        try? await database.clearQuerySyncError(serverID: serverID, queryKey: key.rawValue)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        Logger.sync.log(
          level: SyncFailureClass(error).logLevel(),
          "Kept view '\(view.name, privacy: .public)' failed (\(error)); continuing")
        await recordViewFailure(error, key: key, name: view.name)
      }
      // As in the membership sweep: the `try?` above swallows cancellation.
      try Task.checkCancellation()
    }
    return changes + (try await fetchKeptRows())
  }

  public func syncKeptOfflineView(savedViewID: UInt) async throws -> Int {
    let views = try await database.elements(SavedViewRecord.self, serverID: serverID)
    guard let view = views.first(where: { $0.id == savedViewID }) else { return 0 }
    return try await syncKeptOfflineView(view) + (try await fetchKeptRows())
  }

  /// The members, rows, and cached list of one kept view, from one id request.
  private func syncKeptOfflineView(_ view: SavedView) async throws -> Int {
    let filter = FilterState(savedView: view)
    let key = QueryKey(serverID: serverID, filter: filter)
    // Captured before the request, as in `rewriteQueryMembership`.
    let basis = try await database.queryWriteBasis(queryKey: key, serverID: serverID)
    let ids = try await wrapped.orderedDocumentIDs(filter: filter)
    let joined = try await database.replaceKeptOfflineViewMembers(
      serverID: serverID, savedViewID: view.id, documentIDs: ids)
    // If the user released the view while `orderedDocumentIDs` was in flight,
    // `replaceKeptOfflineViewMembers` wrote nothing — don't fetch rows or stamp
    // the list complete.
    guard try await database.isKeptOfflineView(serverID: serverID, savedViewID: view.id) else {
      return 0
    }
    // Fetch missing rows *before* stamping the cached order complete: if the
    // fetch fails partway through, the list stays unstamped so offline browsing
    // does not trust an order full of skeletons.
    let missing = try await database.documentIDsWithoutRows(serverID: serverID, among: ids)
    var fetched = 0
    if !missing.isEmpty {
      Logger.sync.info(
        "Reconcile: fetching \(missing.count, privacy: .public) kept view document(s) without a row"
      )
      fetched = try await fetchRows(ids: missing)
    }
    // Re-check after the row fetches in case the view was released meanwhile.
    guard try await database.isKeptOfflineView(serverID: serverID, savedViewID: view.id) else {
      return joined + fetched
    }
    // The list is what browsing the view offline reads; the members alone keep
    // its documents. A fill writing the list now writes it in full. Stamp it
    // complete now that every row has been fetched so a kept view never opened
    // online still reads as whole offline.
    if !isFilling(key) {
      _ = try await replaceQueryOrderOwningKey(
        key, orderedIDs: ids, basis: basis, markComplete: true)
    }
    return joined + fetched
  }

  /// Fetch every kept document, for any reason, that has no cached row.
  private func fetchKeptRows() async throws -> Int {
    let missing = try await database.keptOfflineIDsMissingRows(serverID: serverID)
    guard !missing.isEmpty else { return 0 }
    Logger.sync.info(
      "Reconcile: fetching \(missing.count, privacy: .public) kept documents without a row")
    return try await fetchRows(ids: missing)
  }

  public func reconcileSavedViewMembership(progress: SyncProgressReporter?) async throws {
    guard offlineBrowsingMode == .entireLibrary else { return }
    // Nothing cached ⇒ the proactive fill seeds membership first.
    guard try await !database.allDocumentIDs(serverID: serverID).isEmpty else { return }

    // Rebuild the default list + each saved view's order from the cheap Tier-0 id
    // projection. Runs *after* the R3δ pass (which lands new docs at detail), so
    // newly-matched ids already have a `document` row for the FK.
    let savedViews = try await database.elements(SavedViewRecord.self, serverID: serverID)
    let views: [(name: String?, filter: FilterState)] =
      [(nil, .default)] + savedViews.map { ($0.name, FilterState(savedView: $0)) }
    for (index, (name, filter)) in views.enumerated() {
      try Task.checkCancellation()
      progress?(
        SyncActivity(
          stage: .reconcile, detail: name,
          part: SyncActivity.Part(index: index, count: views.count)))
      let key = QueryKey(serverID: serverID, filter: filter)
      do {
        // No hydration: on a cold cache every id can be missing, and filling
        // those in is `fillLibrary`'s job.
        let outcome = try await rewriteQueryMembership(
          key, filter: filter, label: name ?? "default", hydrating: .deferToFill)
        guard outcome == .rewritten else {
          Logger.sync.info(
            "Membership sweep: '\(name ?? "default", privacy: .public)' \(outcome.reason, privacy: .public); skipping"
          )
          continue
        }
        try? await database.clearQuerySyncError(serverID: serverID, queryKey: key.rawValue)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        Logger.sync.log(
          level: SyncFailureClass(error).logLevel(),
          "Membership sweep: '\(name ?? "default", privacy: .public)' failed (\(error)); continuing"
        )
        await recordViewFailure(error, key: key, name: name)
      }
      // Both branches above end on a `try?`, which swallows cancellation along
      // with everything else. On any view but the last, the check at the top of
      // the next iteration catches that; on the last view the loop simply ends
      // and this method returns normally, so `ServerSession.runReconcile` counts
      // a cancelled sweep as one that succeeded. Ask once more here, after the
      // body, so the last view is not a special case.
      //
      // `ServerSession`'s `sweep` helper re-asks the same question before it
      // records an outcome; that is the backstop for this whole family of
      // one-`await`-too-late windows, not a reason to leave them open.
      try Task.checkCancellation()
    }
  }

  public func refreshQueryMembership(filter: FilterState, window: Int) async throws -> Bool {
    let key = QueryKey(serverID: serverID, filter: filter)
    // Pin the key so the reachability sweep doesn't collect it mid-rewrite.
    noteRequested(key)
    let outcome = try await rewriteQueryMembership(
      key, filter: filter, label: "list on screen", hydrating: .window(window))
    return outcome == .rewritten
  }

  /// Re-sync one cached query's ordered membership from the server's id list
  /// (one Tier-0 request).
  ///
  /// A key a fill owns is left to it: interleaving this whole-order rewrite
  /// with the fill's appends would garble the order. Checked again after every
  /// suspension, since a fill can start in any of them.
  private func rewriteQueryMembership(
    _ key: QueryKey, filter: FilterState, label: String, hydrating: MembershipHydration
  ) async throws -> MembershipRewriteOutcome {
    guard !isFilling(key) else { return .leftToFill }
    // Captured before the request: a mark landing while it is in flight keeps
    // the order stale, and an id deleted meanwhile is left out.
    let basis = try await database.queryWriteBasis(queryKey: key, serverID: serverID)
    // Ordered, not the id set: the ids become positions verbatim.
    let ids = try await wrapped.orderedDocumentIDs(filter: filter)
    guard !isFilling(key) else { return .leftToFill }
    try await hydrate(ids, policy: hydrating, label: label)
    guard !isFilling(key) else { return .leftToFill }
    return try await replaceQueryOrderOwningKey(key, orderedIDs: ids, basis: basis)
      ? .rewritten : .takenOver
  }

  /// Fetch the objects `policy` asks for that the cache has no row for. A
  /// failure fails the rewrite, so the list keeps its order rather than
  /// gaining placeholders.
  private func hydrate(
    _ ids: [UInt], policy: MembershipHydration, label: String
  ) async throws {
    guard case .window(let window) = policy else { return }
    let missing = try await database.documentIDsWithoutRows(
      serverID: serverID, among: Array(ids.prefix(window)))
    guard !missing.isEmpty else { return }
    Logger.sync.info(
      "Membership rewrite: '\(label, privacy: .public)' hydrating \(missing.count, privacy: .public) object(s)"
    )
    _ = try await documents(ids: missing)
  }

  /// Rewrite `key`'s membership while *owning* the key, and report whether the
  /// rewrite stood.
  ///
  /// The two `isFilling` guards around the caller used to be enough on their
  /// own, because the write was a blocking main-actor call: nothing could claim
  /// the key between the last check and the committed rewrite. Now that the
  /// write suspends, that window is real — a fill could start inside it and
  /// interleave its page-1 `replaceAll` with this delete-all-and-reinsert,
  /// producing exactly the garbled merge the guards exist to prevent. Claiming
  /// the key for the duration closes it again: a fill starting meanwhile drains
  /// this write (`KeyOwnership.takeOver`) instead of racing it, and the drained sweep leaves
  /// the key to the fill, which writes the better ordering anyway.
  ///
  /// - Returns: `false` if a fill took the key over or a newer rewrite landed
  ///   first, so the caller skips the view rather than clearing its recorded
  ///   sync error.
  private func replaceQueryOrderOwningKey(
    _ key: QueryKey, orderedIDs: [UInt], basis: QueryWriteBasis, markComplete: Bool = false
  ) async throws -> Bool {
    let database = database
    let serverID = serverID
    // `withOwnership` runs the write on an unstructured task — which is what
    // lets it own the key — and so separates the two cancellations: a fill
    // draining us (the write's, reported as `false`) from this sweep being
    // cancelled (ours, thrown). Unasked, the latter would clear the view's
    // recorded sync error and — on the last view — the loop would simply run
    // out, so `ServerSession` would count a cancelled membership sweep as a
    // completed one and advance its freshness stamps on the strength of it.
    return try await activeFills.withOwnership(of: [key]) {
      guard
        try await database.replaceQueryOrder(
          queryKey: key, serverID: serverID, orderedIDs: orderedIDs, basis: basis,
          markComplete: markComplete)
      else { throw CancellationError() }
    }
  }

  public func collectUnreachableQueries() async throws {
    // Deliberately not gated on `offlineBrowsingMode`: `fillQuery` writes a
    // key's rows on every list open in either mode, so orphans accumulate in
    // either mode.
    let savedViews = try await database.elements(SavedViewRecord.self, serverID: serverID)
    let cached = try await database.cachedQueries(serverID: serverID)

    // No suspension from here to the claim below — that is what makes the
    // in-use guarantee hold. `activeFills` and `recentlyRequestedKeys` are
    // main-actor state read *after* the last `await`, so a fill that started
    // during either read above is already in one of them, and a fill that starts
    // after the claim has to drain this sweep (`takeOver`) before it writes.
    var reachable: Set<QueryKey> = [QueryKey(serverID: serverID, filter: .default)]
    for view in savedViews {
      reachable.insert(QueryKey(serverID: serverID, filter: FilterState(savedView: view)))
    }
    reachable.formUnion(activeFills.ownedKeys)
    // Ranked *last*, over what is not already reachable. Ranking the whole
    // cached set would let the default list and the saved views — reachable for
    // their own reasons, whatever their fill stamps say — spend the slots the
    // cap exists to reserve for ad-hoc filters.
    let adHocCandidates = cached.filter { !reachable.contains($0.key) }
    reachable.formUnion(
      QueryRetention.retained(
        adHocCandidates, requested: recentlyRequestedKeys,
        limit: QueryRetentionPolicy.adHocCap))

    let collected = Set(cached.map(\.key).filter { !reachable.contains($0) })
    guard !collected.isEmpty else { return }

    let database = database
    let serverID = serverID
    // Deleting *these* keys, not everything outside `reachable`: a fill for a
    // key that was never cached — so absent from `collected`, so not owned in
    // `activeFills` below and under no obligation to drain this sweep — can
    // commit its page-one rows while the sweep is pending. A `NOT IN (reachable)`
    // delete would take those fresh rows with it and leave the fill appending
    // page two at a nonzero position, i.e. a permanently truncated cached list.
    // Keys that went unreachable since the snapshot are collected next pass.
    let collecting = collected
    // Own every key being collected for the duration of the delete, exactly as
    // `replaceQueryOrderOwningKey` owns the one key it rewrites. A `fillQuery`
    // arriving for one of them now cancels and *awaits* this sweep before its
    // page-1 write, instead of racing it and having its fresh rows deleted from
    // under it. A cancelled sweep throws out of here rather than returning as a
    // clean pass — see `replaceQueryOrderOwningKey` for why that is asked
    // separately from the delete being drained.
    let completed = try await activeFills.withOwnership(of: collected) {
      _ = try await database.pruneQueries(serverID: serverID, collectedKeys: collecting)
    }
    guard completed else {
      // A fill took one of the collected keys over. The rest are still garbage
      // and the next sweep collects them.
      Logger.sync.info("Reachability sweep drained by a fill; retrying next pass")
      return
    }

    Logger.sync.info(
      "Reachability sweep: collected \(collected.count, privacy: .public) orphaned query key(s) for server \(self.serverLogLabel, privacy: .public)"
    )
  }

  /// Per-server delta watermark (newest `modified` applied), in
  /// `server_sync_state` keyed by serverID. Regenerable sync state —
  /// `clearCache` resets it, and an *absent* row just re-baselines on the next
  /// pass.
  ///
  /// An *unreadable* row is a different thing entirely and must not be reported
  /// as absent: the caller reads `nil` as "first run" and re-baselines from the
  /// newest cached document, which any list fill can have placed above the real
  /// watermark. That moves the cursor past every change the real watermark had
  /// not applied yet — and a high-water mark only moves up, so
  /// those documents are unreachable forever. So the failure propagates: the
  /// pass ends without touching the cursor and `ServerSession`'s sweep records
  /// it, leaving the stored watermark intact for the next attempt.
  private func deltaWatermark() async throws -> Date? {
    try await database.deltaWatermark(serverID: serverID)
  }

  /// Establish the delta's starting point when no watermark is stored: the
  /// newest `modified` among this server's cached rows, stored as the watermark
  /// and returned, or `nil` if there is nothing to baseline from.
  ///
  /// Throws if the baseline cannot be stored, so the walk never starts from one
  /// that is not on disk. Otherwise an interrupted first pass would re-baseline
  /// from a cache whose newest row a list fill may have moved up meanwhile,
  /// above changes that pass had not applied.
  ///
  /// Covers every edit made after all cached rows were fetched: a cached
  /// `modified` is a server timestamp no later than its row's fetch, so such an
  /// edit is at or above the baseline. An edit that predates the fetch of some
  /// newer-modified row can fall below it and stays stale until a fill
  /// refreshes it. Baselining from the oldest cached row would cover that, but
  /// can page the whole library on first run.
  private func establishDeltaBaseline() async throws -> Date? {
    if let newest = try await database.baselineDeltaWatermark(serverID: serverID) {
      return newest
    }
    // Cached rows without a `modified` should not exist; fall back to the
    // server's newest document, which applies nothing below it.
    var newestFirst = FilterState.empty
    newestFirst.sortField = .modified
    newestFirst.sortOrder = .descending
    let source = try wrapped.documents(filter: newestFirst)
    guard let newest = try await source.fetch(limit: 1).first?.modified else { return nil }
    try await database.setDeltaWatermark(newest, serverID: serverID)
    return newest
  }

  /// Commit the cursor, swallowing an ordinary persistence failure (the pass
  /// re-applies the page next time) but *not* a cancellation.
  ///
  /// This is the delta's last `await` on its final page: `isExhausted` doesn't
  /// throw, and under *Recently browsed* the membership sweep behind it no-ops,
  /// so a swallowed cancellation here would let `reconcileDocumentChanges`
  /// return normally with the cursor uncommitted — and `ServerSession` would
  /// stamp the pass as clean over a delta that never landed.
  private func setDeltaWatermark(_ date: Date) async throws {
    do {
      try await database.setDeltaWatermark(date, serverID: serverID)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      Logger.sync.error("setDeltaWatermark failed: \(error)")
    }
  }

  public func nextAsn() async throws -> UInt {
    try await wrapped.nextAsn()
  }

  public func metadata(documentId: UInt) async throws -> Metadata {
    do {
      return try await refreshMetadata(documentId: documentId)
    } catch let error where Self.mayServeCache(after: error) {
      if let cached = try await database.fileMetadata(serverID: serverID, documentID: documentId) {
        Logger.shared.log(
          level: SyncFailureClass(error).readFallbackLogLevel,
          "metadata(documentId:) network failed (\(error)); serving cached")
        return cached
      }
      throw error
    }
  }

  /// `metadata(documentId:)` without the cache fallback: fetches, writes
  /// through, and throws if the request fails.
  private func refreshMetadata(documentId: UInt) async throws -> Metadata {
    try await database.refreshFileMetadata(serverID: serverID, documentID: documentId) {
      [wrapped] in try await wrapped.metadata(documentId: documentId)
    }
  }

  /// One request of the detail fill, written through; the error if it failed.
  private func fetchDetail(_ fetch: DetailFetch) async -> (any Error)? {
    do {
      switch fetch {
      case .metadata(let id):
        // Not `metadata(documentId:)`: its fallback would serve the outdated
        // row this is replacing and count a failed request as fetched.
        _ = try await refreshMetadata(documentId: id)
      case .notes(let id):
        _ = try await notes(documentId: id)
      }
      return nil
    } catch {
      return error
    }
  }

  public func notes(documentId: UInt) async throws -> [Document.Note] {
    do {
      let fetched = try await wrapped.notes(documentId: documentId)
      try await database.setNotes(fetched, serverID: serverID, documentID: documentId)
      return fetched
    } catch let error where Self.mayServeCache(after: error) {
      // `nil` (never cached) is distinct from `[]` (cached, no notes): only the
      // former propagates the network error.
      if let cached = try await database.notes(serverID: serverID, documentID: documentId) {
        Logger.shared.log(
          level: SyncFailureClass(error).readFallbackLogLevel,
          "notes(documentId:) network failed (\(error)); serving cached")
        return cached
      }
      throw error
    }
  }

  public func createNote(documentId: UInt, note: ProtoDocument.Note) async throws
    -> [Document.Note]
  {
    // Pessimistic: the server returns the updated full list, which we write
    // through so the cached notes stay consistent without a re-fetch.
    let updated = try await wrapped.createNote(documentId: documentId, note: note)
    await commitCache("createNote(documentId:)", heal: .documents) { [database, serverID] in
      try await database.setNotes(updated, serverID: serverID, documentID: documentId)
    }
    return updated
  }

  public func deleteNote(id: UInt, documentId: UInt) async throws -> [Document.Note] {
    let updated = try await wrapped.deleteNote(id: id, documentId: documentId)
    await commitCache("deleteNote(id:documentId:)", heal: .documents) { [database, serverID] in
      try await database.setNotes(updated, serverID: serverID, documentID: documentId)
    }
    return updated
  }

  public func shareLinks(documentId: UInt) async throws -> [DataModel.ShareLink] {
    try await wrapped.shareLinks(documentId: documentId)
  }

  public func trash() async throws -> [Document] {
    try await wrapped.trash()
  }

  public func restoreTrash(documents: [UInt]) async throws {
    try await wrapped.restoreTrash(documents: documents)
    // They exist again, so a list write in flight across their deletion may
    // keep them.
    database.forgetDocumentDeletions(documents, serverID: serverID)
  }

  public func emptyTrash(documents: [UInt]) async throws {
    try await wrapped.emptyTrash(documents: documents)
  }

  public func thumbnail(document: Document) async throws -> Image? {
    try await wrapped.thumbnail(document: document)
  }

  public func thumbnailData(document: Document) async throws -> Data {
    try await wrapped.thumbnailData(document: document)
  }

  public nonisolated func thumbnailRequest(document: Document) throws -> URLRequest {
    try wrapped.thumbnailRequest(document: document)
  }

  public func downloadRequest(documentID: UInt, version: UInt?) throws -> URLRequest {
    try wrapped.downloadRequest(documentID: documentID, version: version)
  }

  public func thumbnailRequest(documentID: UInt, version: UInt?) throws -> URLRequest {
    try wrapped.thumbnailRequest(documentID: documentID, version: version)
  }

  public func download(
    document: Document, original: Bool,
    progress: (@Sendable (Double) -> Void)?
  ) async throws -> URL {
    try await wrapped.download(document: document, original: original, progress: progress)
  }

  public func storedDownload(document: Document, original: Bool) async -> URL? {
    await wrapped.storedDownload(document: document, original: original)
  }

  public func storedText(document: Document) async -> String? {
    await wrapped.storedText(document: document)
  }

  public func suggestions(documentId: UInt) async throws -> Suggestions {
    try await wrapped.suggestions(documentId: documentId)
  }

  // MARK: - Server / share links / settings (forwarded)

  public func remoteVersion() async throws -> RemoteVersion {
    try await wrapped.remoteVersion()
  }

  public func create(shareLink: ProtoShareLink) async throws -> DataModel.ShareLink {
    try await wrapped.create(shareLink: shareLink)
  }

  public func delete(shareLink: DataModel.ShareLink) async throws {
    try await wrapped.delete(shareLink: shareLink)
  }

  public func update(settings: UISettingsSettings) async throws {
    try await wrapped.update(settings: settings)
    // Write the new settings through to the cached `ui_settings` singleton (the
    // server returns no body), merging onto the cached user/permissions, so the
    // live observation repaints `settings` (e.g. saved-view visibility).
    //
    // `updateUISettings` does the read, the merge and the write in a single
    // transaction: split across two accessors, an element sync writing a
    // freshly-fetched row in between would be overwritten by a merge built on
    // the pre-sync user and permission matrix. `commitCache` covers the other
    // half — cancelled here, the server would be holding settings the cached
    // singleton denies.
    await commitCache("update(settings:)", heal: .elements) { [database, serverID] in
      try await database.updateUISettings(serverID: serverID) { current in
        UISettings(user: current.user, settings: settings, permissions: current.permissions)
      }
    }
  }

  // MARK: - Tasks (forwarded)

  public func task(id: UInt) async throws -> PaperlessTask? {
    try await wrapped.task(id: id)
  }

  public func task(uuid: UUID) async throws -> PaperlessTask? {
    try await wrapped.task(uuid: uuid)
  }

  public func tasks(limit: UInt) async throws -> [PaperlessTask] {
    try await wrapped.tasks(limit: limit)
  }

  public func tasks() throws -> Wrapped.Tasks {
    try wrapped.tasks()
  }

  public func acknowledge(tasks: [UInt]) async throws {
    try await wrapped.acknowledge(tasks: tasks)
  }

  // MARK: - Infrastructure pass-throughs

  public nonisolated var imageSessionDelegate: (any URLSessionDelegate)? {
    wrapped.imageSessionDelegate
  }

  public func supports(feature: BackendFeature) -> Bool {
    wrapped.supports(feature: feature)
  }
}
