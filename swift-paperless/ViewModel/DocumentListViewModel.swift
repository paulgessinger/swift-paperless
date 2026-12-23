//
//  DocumentListViewModel.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 14.05.2024.
//

import AppShared
import AppViews
import Common
import DataModel
import Foundation
import Networking
import Nuke
import Observation
import Persistence
import SwiftUI
import os

/// Drives the document list as a **source-of-truth observer**: `documents` is
/// assigned from a GRDB `observeDocumentPrefix` live query, never a network
/// fetch. The network's only job is to *fill* the cache (`fillDocumentQuery`).
///
/// The observed window is a **growing prefix** `[0, prefixLimit)` (offset 0, only
/// `prefixLimit` grows). Scrolling near the end bumps `prefixLimit` in coarse
/// steps and re-subscribes; scrolling back is free (the rows are already inside
/// the prefix). This needs only the forgiving "near the bottom" heuristic — no
/// precise visible-set tracking — so it tolerates SwiftUI's unreliable cell
/// lifecycle the same way the old append-only paging did.
@MainActor
@Observable
class DocumentListViewModel {
  private var store: DocumentStore
  private var source: DocumentListSource
  private var errorController: ErrorController

  /// Assigned by the document observation; never a network fetch. Entries are
  /// `.loaded` documents or `.skeleton(id:)` placeholders for members whose
  /// object isn't cached yet.
  var documents: [DocumentEntry] = []

  /// The local view ``documents`` belong to. When it changes, it is set only
  /// once the rows have animated to the new list: the filter bar and the
  /// scroll to the top follow it, and moving the inset above the list while
  /// the rows move made them overlap.
  private(set) var documentsLocalView: LocalView?
  var ready = false
  var noPermissions = false

  /// Server-reported total, from the query-status observation. Drives the count
  /// pill and the "has anything at all" gate — *not* the scroll extent, which
  /// follows the loaded prefix, since the list only ever renders `documents`.
  var totalCount: UInt?

  /// True while a fill (page-1 await) or refresh is in flight.
  var isFetching: Bool { fillsInFlight > 0 }

  /// How many fills the list has started and not yet finished.
  ///
  /// Counted rather than flagged because two can overlap — a pull-to-refresh
  /// during the initial load, a filter change during a refresh — and the
  /// superseded one runs on to its own `defer` after the newer one has already
  /// claimed the flag. Clearing it there said "idle" while a fill was still in
  /// flight, and an empty cache reads that as "No documents".
  private var fillsInFlight = 0

  /// The observed query was just switched to and its fill hasn't reported back
  /// yet. Without this, the element sync that precedes a filter change's fill
  /// is a window in which an uncached query reads as "No documents".
  private var awaitingFill = false

  /// Why the most recent fill of the observed query stopped — at page 1 or
  /// while paging the rest — or `nil` if it hasn't failed. Scoped to the query
  /// on screen: switching queries clears it, and a superseded fill can't set it.
  private var fillError: (any Error)?

  /// The cached order is the observed query's complete membership (from the
  /// query-status observation). Tells a truncated cache from a whole one when
  /// the fill fails.
  private var isCacheComplete = false

  /// Another fill took the observed query over from the list's (see
  /// ``DocumentListFillTracking``), and the list is waiting for it to finish.
  private var isFollowingReplacement = false

  /// A fill that took the query over has ended, and the cache it left isn't
  /// complete. There is no error to show for it: it was another fill's.
  private var replacementStoppedShort = false

  /// What the list shows: rows, placeholders, the empty state, or the
  /// load-failure state — and whether the rows are a known-truncated answer.
  var state: DocumentListState {
    DocumentListState(
      hasRows: !documents.isEmpty,
      isFetching: isFetching || awaitingFill || isEvaluatingLocally,
      isFillTakenOver: isFollowingReplacement,
      totalCount: totalCount,
      isCacheComplete: isCacheComplete,
      fillFailed: fillError != nil || replacementStoppedShort,
      // No rows yet is not "no matches" while the evaluation runs.
      localAnswer: isEvaluatingLocally ? .updating : localAnswer)
  }

  /// The filter the list evaluates over the stored documents while it shows
  /// that result instead of the server's. See ``showLocalAnswer(for:ifEmpty:)``.
  private var localFilter: FilterState?

  /// The local result was asked for and its first rows aren't in yet.
  private var isEvaluatingLocally = false

  /// Keeps the banner back until the first local result is in, since the device
  /// may turn out not to be able to evaluate the filter.
  private var isLocalAnswerPending = false

  /// The last fill couldn't reach the server, or the device is offline. Kept
  /// across queries and while a retry runs, until the server answers.
  private var isServerUnreachable = false

  /// The user asked for a retry from the list, and it is still running.
  private(set) var isRetrying = false

  /// Set while the list shows the result from the stored documents. Stays
  /// `offline` through retries: each one would otherwise change the banner
  /// twice, the automatic ones included.
  var localAnswer: LocalAnswerStatus? {
    guard localFilter != nil, !isLocalAnswerPending else { return nil }
    if isServerUnreachable { return .offline }
    return isFetching || awaitingFill || isFollowingReplacement ? .updating : .offline
  }

  /// The filter on screen has a rule the device can't evaluate, so there is no
  /// answer to show when the server can't be reached.
  private(set) var needsServer = false

  /// A list the app keeps itself: served from the database, never filled.
  private var isLocalView: Bool { source.localView != nil }

  /// Which list the failure belongs to, for wording it.
  var scope: DocumentListScope {
    guard let filter = source.filter else {
      return DocumentListScope(
        localView: source.localView, savedView: nil, modified: false, filtering: false)
    }
    let savedView = filter.savedView.flatMap { store.savedViews[$0] }
    return DocumentListScope(
      savedView: filter.savedView,
      modified: savedView.map { filter.isModified(from: $0) } ?? false,
      filtering: filter.filtering)
  }

  /// The failed fill's error, as the user-facing text the error banners use.
  var fillErrorDescription: String? {
    fillError.map { errorController.describe($0) }
  }

  /// The failed fill's error with its headline and full text kept apart, for
  /// surfaces too small for the whole description.
  var fillFailure: (any DisplayableError)? {
    fillError.map { errorController.displayableError(for: $0) }
  }

  // Growing-prefix state.
  @ObservationIgnored private var queryKey: QueryKey?
  @ObservationIgnored private var prefixLimit: Int
  @ObservationIgnored private nonisolated(unsafe) var fill: QueryFillHandle?
  @ObservationIgnored private nonisolated(unsafe) var documentTask: Task<Void, Never>?
  @ObservationIgnored private nonisolated(unsafe) var statusTask: Task<Void, Never>?
  @ObservationIgnored private nonisolated(unsafe) var completionTask: Task<Void, Never>?
  @ObservationIgnored private nonisolated(unsafe) var staleResyncTask: Task<Void, Never>?
  @ObservationIgnored private nonisolated(unsafe) var localAnswerTask: Task<Void, Never>?
  /// The server has answered the query on screen since the list switched to it.
  @ObservationIgnored private var serverAnswered = false
  /// The observed query's order-stale flag and mark counter as last seen,
  /// `nil` until the status observation first reports for it.
  @ObservationIgnored private var lastOrderMark: (stale: Bool, generation: QueryOrderGeneration)?
  /// Bumped whenever the list moves on from a fill (a newer fill, a query
  /// switch, a teardown), so an older fill's late outcome is dropped rather
  /// than reported against whatever is on screen now.
  @ObservationIgnored private var fillGeneration = 0

  private let initialLimit = 250
  private let widenStep = 250
  private let fetchMargin = 25
  /// How long the server gets before the list shows the answer from the stored
  /// documents. Long enough that a normal request never shows one, so the list
  /// doesn't swap one set of documents for another.
  private let localAnswerDelay: Duration = .milliseconds(1500)
  /// How long the previous filter's rows may stay while the device evaluates
  /// the new one, before placeholders replace them.
  private let localPlaceholderDelay: Duration = .milliseconds(300)
  /// How old the server's cached answer to an ad-hoc filter may be to be shown
  /// without the server. Documents cached since are missing from it, which the
  /// device's own evaluation finds.
  private let cachedAnswerMaxAge: TimeInterval = 24 * 60 * 60

  @ObservationIgnored private var prefetchedIds: Set<UInt> = []
  private var imagePrefetcher: ImagePrefetcher
  private var prefetchPipeline: ImagePipeline

  init(
    store: DocumentStore,
    source: DocumentListSource,
    errorController: ErrorController
  ) {
    self.store = store
    self.source = source
    self.errorController = errorController
    prefixLimit = initialLimit
    let prefetchPipeline = store.imagePipeline
    self.prefetchPipeline = prefetchPipeline
    imagePrefetcher = ImagePrefetcher(pipeline: prefetchPipeline)
    imagePrefetcher.didComplete = {
      Logger.shared.debug("Thumbnail prefetching completed")
    }
  }

  deinit {
    documentTask?.cancel()
    statusTask?.cancel()
    completionTask?.cancel()
    localAnswerTask?.cancel()
    fill?.cancel()
  }

  // MARK: - Loading

  func load() async {
    Logger.shared.debug("DocumentListViewModel.load")
    // Idempotent: the observation owns `documents`, so a second `.task` firing
    // must not re-subscribe / re-fill.
    guard documentTask == nil else { return }

    // Cached rows first: the sync below can take a full timeout when the
    // server is unreachable. An empty cache stays on placeholders via `state`.
    if hasViewPermission(), let key = store.documentQueryKey(source: source) {
      subscribe(to: key, resettingWindow: true)
      ready = true
    }

    // Up-to-date permissions (soft: a sync failure leaves cached perms in place).
    try? await store.fetchUISettings()
    guard hasViewPermission() else {
      teardown()
      documents = []
      noPermissions = true
      ready = true
      return
    }
    noPermissions = false

    guard let key = store.documentQueryKey(source: source) else {
      // No caching backend (e.g. logged out) — nothing to show.
      ready = true
      return
    }
    if key != queryKey {
      subscribe(to: key, resettingWindow: true)
    }
    if isLocalView {
      awaitingFill = false
      ready = true
      return
    }
    do {
      try await runFill()
    } catch {
      // Initial load never toasts: offline shows whatever is cached. A failure
      // still reaches the list itself through `state`, so an empty cache reads
      // as "couldn't load", not as "no documents".
      Logger.shared.error("Document fill failed (offline?): \(error)")
    }
    ready = true
  }

  func reload() async {
    Logger.shared.debug("DocumentListViewModel.reload")
    teardown()
    documents = []
    prefetchedIds = []
    ready = false
    await load()
  }

  /// Pull-to-refresh / filter change: re-sync elements, re-point the observation
  /// if the query changed, and re-fill from the network.
  ///
  /// The element sync and the document fill are independent network passes that
  /// both fail when offline. We collect the *first* error and surface a single
  /// toast at the end, so a pull-to-refresh while offline doesn't stack two
  /// identical alerts.
  func refresh(source: DocumentListSource? = nil, userInitiated: Bool = false) async {
    if let source {
      self.source = source
      // Switch the observation before the element sync, not after it: the sync
      // can take a full timeout when the server is unreachable, and for that
      // whole time the list would otherwise keep showing the previous query's
      // rows — or its failure — under the new filter.
      if let key = store.documentQueryKey(source: source), key != queryKey {
        subscribe(to: key, resettingWindow: true)
      }
    }

    // Say "offline" up front: the passes below mostly fall back to the cache
    // rather than throwing, so waiting for an error would say nothing at all.
    // Remembered, so the error path below doesn't say it a second time.
    let announcedOffline = userInitiated && errorController.noteOfflineIfNeeded()

    var firstError: (any Error)?
    do {
      try await store.sync(userInitiated: userInitiated)
    } catch {
      Logger.shared.error("Element sync during refresh failed: \(error)")
      firstError = error
    }

    guard hasViewPermission() else {
      noPermissions = true
      awaitingFill = false
      surface(firstError, userInitiated: userInitiated, announcedOffline: announcedOffline)
      return
    }
    noPermissions = false

    guard let key = store.documentQueryKey(source: self.source) else {
      awaitingFill = false
      surface(firstError, userInitiated: userInitiated, announcedOffline: announcedOffline)
      return
    }
    if key != queryKey {
      subscribe(to: key, resettingWindow: true)
    }
    if isLocalView {
      // The sync above is the refresh: its reconcile fetches the members'
      // missing rows and tops the downloads up.
      awaitingFill = false
      surface(firstError, userInitiated: userInitiated, announcedOffline: announcedOffline)
      return
    }
    do {
      try await runFill()
    } catch {
      Logger.shared.error("Document fill failed (offline?): \(error)")
      if firstError == nil { firstError = error }
    }

    // The list already says the load failed, in place; a toast on top would
    // report the same thing twice.
    let state = state
    if fillError != nil,
      state.content == .unavailable || state.isIncomplete || localFilter != nil
    {
      return
    }
    surface(firstError, userInitiated: userInitiated, announcedOffline: announcedOffline)
  }

  /// The load-failure state's retry: fill the query on screen again.
  ///
  /// Only the fill, not a whole `refresh`: the element sync that runs first
  /// there can sit out a full timeout against an unreachable server, during
  /// which the tap would appear to do nothing. The fill flips the list to
  /// placeholders at once. Not a user-initiated refresh as far as errors go —
  /// the outcome shows in the list itself — but an offline device still gets
  /// the offline indicator, so the tap visibly answers.
  func retry() async {
    guard queryKey != nil, !isLocalView else { return }
    errorController.noteOfflineIfNeeded()
    isRetrying = true
    defer { isRetrying = false }
    do {
      try await runFill()
    } catch {
      Logger.shared.error("Document fill retry failed: \(error)")
    }
  }

  /// Fill the query on screen again if its last fill failed and nothing is
  /// filling it now. For when the server may be reachable again (the app came
  /// back, the link changed), so the failure state doesn't wait for a tap. The
  /// outcome shows in the list, as for `retry()`, without its offline notice.
  func retryIfFailed() async {
    guard queryKey != nil, fillError != nil || replacementStoppedShort, fillsInFlight == 0
    else { return }
    Logger.shared.info("Retrying the failed document fill")
    do {
      try await runFill()
    } catch {
      Logger.shared.error("Automatic document fill retry failed: \(error)")
    }
  }

  private func surface(_ error: (any Error)?, userInitiated: Bool, announcedOffline: Bool) {
    guard userInitiated, !announcedOffline, let error else { return }
    errorController.push(readError: error)
  }

  /// Kick the eager fill: page 1 awaited (DB write → observation repaints), the
  /// rest paged in the background. Throws the underlying error so the caller
  /// decides whether to surface it (coalesced with the element-sync error).
  ///
  /// A failure is also recorded as `fillError` for the query on screen — page 1
  /// here, the background paging via `watchCompletion` — so the list can tell a
  /// failed load from a query with no matches.
  private func runFill() async throws {
    guard let filter = source.filter else { return }
    fillsInFlight += 1
    defer { fillsInFlight -= 1 }
    fill?.cancel()
    fillGeneration += 1
    let generation = fillGeneration
    // This fill takes the key back from whatever the list was following.
    isFollowingReplacement = false
    replacementStoppedShort = false
    do {
      let handle = try await store.fillDocumentQuery(filter: filter)
      // A newer fill (or a query switch) started while page 1 was in flight:
      // this outcome no longer describes the list on screen.
      guard generation == fillGeneration else { return }
      fill = handle
      // Adopt the fill's authoritative count immediately. `observeQueryStatus`
      // would deliver the same number, but only a beat *after* the page-1 write
      // — and in that beat `documents` is still the pre-emission `[]`. Without
      // this, switching to a not-yet-cached view momentarily reads as
      // `documents.isEmpty && !isFetching && totalCount == 0` and flashes
      // "No documents" before the observation repaints. Setting it here keeps
      // the empty-state guard on the loading branch until the rows arrive.
      totalCount = handle.totalCount
      fillError = nil
      awaitingFill = false
      showServerAnswer(for: handle.queryKey)
      watchCompletion(of: handle, generation: generation)
    } catch {
      // Judged like the background paging in `watchCompletion`. A cancellation
      // here is another fill draining ours before page 1 landed.
      let end: DocumentListFillTracking.End = error.isCancellationError ? .cancelled : .failed
      switch DocumentListFillTracking.followUp(
        after: end, isCurrent: generation == fillGeneration)
      {
      case .none:
        break
      case .recordFailure:
        awaitingFill = false
        fillError = error
        isServerUnreachable = Self.isUnreachable(error)
        if let queryKey {
          if isServerUnreachable {
            await showLocalAnswer(for: queryKey, ifEmpty: false)
          } else {
            // The server answered, with an error: that is what the list shows.
            localAnswerTask?.cancel()
            showCachedAnswer(for: queryKey)
          }
        }
      case .followReplacement:
        awaitingFill = false
        // Set before the task starts, so no render pass sees an empty, idle list.
        isFollowingReplacement = true
        if let queryKey {
          startFollowingReplacement(of: queryKey, generation: generation)
        } else {
          // Nothing subscribed to follow; don't strand the placeholders.
          isFollowingReplacement = false
        }
      }
      throw error
    }
  }

  /// Follow a replacement for a fill drained before page 1 landed, which left
  /// no handle for `watchCompletion`. Runs in the completion slot, so a query
  /// switch, a newer fill or a teardown cancels it.
  private func startFollowingReplacement(of key: QueryKey, generation: Int) {
    completionTask?.cancel()
    completionTask = Task { @MainActor [weak self] in
      await self?.followReplacement(of: key, generation: generation)
    }
  }

  /// Follow the background paging to its end. Its failure is otherwise only
  /// logged by the repository, leaving the list stopped at whatever page it
  /// reached with nothing to say it is incomplete.
  private func watchCompletion(of handle: QueryFillHandle, generation: Int) {
    completionTask?.cancel()
    completionTask = Task { @MainActor [weak self] in
      let end: DocumentListFillTracking.End
      var failure: (any Error)?
      do {
        try await handle.awaitCompletion()
        end = .finished
      } catch let error where error.isCancellationError {
        end = .cancelled
      } catch {
        end = .failed
        failure = error
      }
      guard let self else { return }
      // Every cancellation the list causes itself bumps the generation first,
      // so a cancellation that is still current came from another fill.
      switch DocumentListFillTracking.followUp(
        after: end, isCurrent: generation == fillGeneration)
      {
      case .none:
        return
      case .recordFailure:
        if let failure {
          Logger.shared.error("Document fill stopped before the end of the query: \(failure)")
        }
        fillError = failure
        if let failure { isServerUnreachable = Self.isUnreachable(failure) }
      case .followReplacement:
        await followReplacement(of: handle.queryKey, generation: generation)
      }
    }
  }

  /// Another fill (the library sweep, typically) took the query over and
  /// cancelled the list's. Wait for the key's writers to finish, then judge the
  /// outcome from the cache, since the replacement's error isn't visible here.
  /// Meanwhile the list counts as fetching: something is filling its query.
  private func followReplacement(of key: QueryKey, generation: Int) async {
    // A queued follow-up can start after the list moved on. The newer fill or
    // query switch has already reset the flag; setting it again would leave
    // that query on placeholders.
    guard generation == fillGeneration else { return }
    Logger.shared.info("Document fill was taken over by another fill; following it")
    isFollowingReplacement = true
    await store.waitForQueryWriters(queryKey: key)
    let status = try? await store.queryStatus(queryKey: key)
    // The list moved on while waiting: a newer fill or query switch owns the
    // state now, and has reset it.
    guard generation == fillGeneration else { return }
    isFollowingReplacement = false
    // Read the status here rather than trust the observation, which lands a
    // beat after the replacement's final write.
    if let status { isCacheComplete = status.isComplete }
    if isCacheComplete { showServerAnswer(for: key) }
    if DocumentListFillTracking.replacementStoppedShort(isCacheComplete: isCacheComplete) {
      Logger.shared.error("The fill that took over the document list stopped short")
      replacementStoppedShort = true
    }
  }

  // MARK: - Answer from the stored documents

  private static func isUnreachable(_ error: any Error) -> Bool {
    [.offline, .unreachable].contains(SyncFailureClass(error))
  }

  /// Show the local answer for `key` if the server stays silent: at once when
  /// it is known to be unreachable, after ``localAnswerDelay`` otherwise.
  private func scheduleLocalAnswer(for key: QueryKey) {
    localAnswerTask?.cancel()
    let isUnreachable = isServerUnreachable
    localAnswerTask = Task { @MainActor [weak self, localAnswerDelay] in
      if !isUnreachable { try? await Task.sleep(for: localAnswerDelay) }
      guard !Task.isCancelled else { return }
      await self?.showLocalAnswer(for: key, ifEmpty: !isUnreachable)
    }
  }

  /// Go from one filter's local result to `filter`'s without leaving it, so
  /// the rows and the banner change in place. A cached answer of the server's
  /// still takes precedence, see ``prefersCachedAnswer(_:)``.
  private func replaceLocalAnswer(with filter: FilterState, for key: QueryKey) {
    documentTask?.cancel()
    localFilter = filter
    isEvaluatingLocally = true
    localAnswerTask?.cancel()
    localAnswerTask = Task { @MainActor [weak self, store, localPlaceholderDelay] in
      let cached = try? await store.queryStatus(queryKey: key)
      guard !Task.isCancelled, let self, queryKey == key, localFilter != nil else { return }
      if prefersCachedAnswer(cached) {
        showCachedAnswer(for: key)
        return
      }
      startLocalObservation(filter, for: key, limit: prefixLimit)
      try? await Task.sleep(for: localPlaceholderDelay)
      guard !Task.isCancelled, queryKey == key, isEvaluatingLocally else { return }
      documents = []
    }
  }

  /// Whether the server's cached answer is shown rather than the device's own:
  /// it is complete and, for an ad-hoc filter, recent. The default list and the
  /// saved views show theirs at any age: they are the lists the app opens on,
  /// and with the entire library offline the sync keeps them current.
  private func prefersCachedAnswer(_ cached: QueryStatus?) -> Bool {
    guard let cached, cached.isComplete else { return false }
    return scope != .filtered
      || cached.isComplete(since: Date(timeIntervalSinceNow: -cachedAnswerMaxAge))
  }

  /// Show the filter's result from the stored documents, unless the server
  /// has answered (with documents or with an error), its cached answer is
  /// preferred (``prefersCachedAnswer(_:)``), or the filter can't be evaluated on the device.
  ///
  /// - Parameter ifEmpty: Only while the list shows nothing. `false` once the
  ///   fill has failed, where a truncated cached answer gives way too.
  private func showLocalAnswer(for key: QueryKey, ifEmpty: Bool) async {
    guard queryKey == key, localFilter == nil, !serverAnswered, !needsServer,
      let filter = source.filter,
      fillError.map(Self.isUnreachable) ?? true
    else { return }
    let cached = try? await store.queryStatus(queryKey: key)
    // The list moved on, or the server answered, while this ran.
    guard queryKey == key, localFilter == nil, !serverAnswered, !prefersCachedAnswer(cached),
      fillError.map(Self.isUnreachable) ?? true, !ifEmpty || documents.isEmpty
    else { return }
    Logger.shared.info("Showing the document list from the stored documents")
    localFilter = filter
    isEvaluatingLocally = true
    isLocalAnswerPending = true
    startLocalObservation(filter, for: key, limit: prefixLimit)
  }

  /// The server answered `key`: go back to its rows if the local result is up.
  private func showServerAnswer(for key: QueryKey) {
    serverAnswered = true
    isServerUnreachable = false
    needsServer = false
    localAnswerTask?.cancel()
    showCachedAnswer(for: key)
  }

  /// Drive the list from `key`'s cached answer again if the local result is up.
  private func showCachedAnswer(for key: QueryKey) {
    guard localFilter != nil, queryKey == key else { return }
    localFilter = nil
    isEvaluatingLocally = false
    isLocalAnswerPending = false
    startStatusObservation(key)
    startDocumentObservation(key, limit: prefixLimit)
  }

  /// Drive the list from `filter` evaluated over the stored documents, in
  /// place of `key`'s cached answer. A filter the device can't evaluate puts
  /// the cached answer back.
  private func startLocalObservation(_ filter: FilterState, for key: QueryKey, limit: Int) {
    documentTask?.cancel()
    documentTask = Task { @MainActor [weak self] in
      guard let store = self?.store else { return }
      do {
        for try await result in store.observeLocalDocuments(matching: filter, limit: limit) {
          guard let self else { break }
          switch result {
          case .answered(let local):
            let docs = local.documents.map { DocumentEntry.loaded($0) }
            documents = docs
            isEvaluatingLocally = false
            isLocalAnswerPending = false
            totalCount = UInt(local.totalCount)
            settleInboxTagRemovals(in: docs)
            prefetchThumbnails(for: docs)
          case .unsupported:
            guard queryKey == key, localFilter != nil else { return }
            needsServer = true
            showCachedAnswer(for: key)
            return
          }
        }
      } catch is CancellationError {
      } catch {
        Logger.shared.error("Local document observation terminated: \(error)")
        // Without a local result the list is the cached answer and its failure.
        self?.showCachedAnswer(for: key)
      }
    }
  }

  // MARK: - Viewed stamp

  /// The list is on screen again, e.g. returned to from a pushed document. Its
  /// first appearance has no key yet; `subscribe` stamps that one.
  ///
  /// Not re-sent on foregrounding, which fires no appear. It doesn't need to be:
  /// the *Recently browsed* cap only runs before any list is open.
  func noteAppeared() {
    guard let queryKey else { return }
    markViewed(queryKey)
  }

  private func markViewed(_ key: QueryKey) {
    Task { [store] in await store.markDocumentQueryViewed(key) }
  }

  // MARK: - Growing-prefix windowing (no network)

  func fetchMoreIfNeeded(currentIndex: Int) {
    guard let queryKey else { return }
    // Only grow, and only when the prefix is actually full (more may exist).
    guard documents.count >= prefixLimit else { return }
    guard currentIndex + fetchMargin >= prefixLimit else { return }
    prefixLimit += widenStep
    if let localFilter {
      startLocalObservation(localFilter, for: queryKey, limit: prefixLimit)
    } else {
      startDocumentObservation(queryKey, limit: prefixLimit)
    }
  }

  // MARK: - Observation

  private func subscribe(to key: QueryKey, resettingWindow: Bool) {
    queryKey = key
    // A list newly on screen: the first load, a filter change, a view switch.
    markViewed(key)
    if resettingWindow {
      prefixLimit = initialLimit
      prefetchedIds = []
    }
    // A different query: the previous one's fill outcome says nothing about
    // this one, and its fill is not ours to report any more.
    fillGeneration += 1
    completionTask?.cancel()
    completionTask = nil
    fillError = nil
    isFollowingReplacement = false
    replacementStoppedShort = false
    isCacheComplete = false
    // Local views are served straight from the database and never filled.
    awaitingFill = !isLocalView
    lastOrderMark = nil
    staleResyncTask?.cancel()
    staleResyncTask = nil
    let showedLocalAnswer = localFilter != nil
    localFilter = nil
    isEvaluatingLocally = false
    isLocalAnswerPending = false
    needsServer = false
    serverAnswered = false
    if errorController.isOffline?() == true { isServerUnreachable = true }
    startStatusObservation(key)
    // The server was slow or unreachable a moment ago: don't give it the delay
    // again, which would take the banner down and bring it back.
    if showedLocalAnswer, let filter = source.filter {
      replaceLocalAnswer(with: filter, for: key)
      return
    }
    startDocumentObservation(key, limit: prefixLimit)
    if !isLocalView {
      scheduleLocalAnswer(for: key)
    }
  }

  private func startDocumentObservation(_ key: QueryKey, limit: Int) {
    documentTask?.cancel()
    documentTask = Task { @MainActor [weak self] in
      // Re-check `self` inside the loop, not before it: a `guard let self` out
      // here stays strong across every suspension, and this task is stored on
      // the view model — so neither would ever deallocate.
      guard let store = self?.store else { return }
      let localView = self?.source.localView
      do {
        for try await docs in store.observeDocumentPrefix(queryKey: key, limit: limit) {
          guard let self else { break }
          if documentsLocalView != localView, !documents.isEmpty {
            withAnimation {
              documents = docs
            } completion: { [weak self] in
              // A switch back before the rows settled already set the marker
              // for the list on screen.
              guard let self, source.localView == localView else { return }
              withAnimation {
                documentsLocalView = localView
              }
            }
          } else {
            documentsLocalView = localView
            documents = docs
          }
          settleInboxTagRemovals(in: docs)
          prefetchThumbnails(for: docs)
        }
      } catch is CancellationError {
      } catch {
        Logger.shared.error("Document observation terminated: \(error)")
      }
    }
  }

  private func startStatusObservation(_ key: QueryKey) {
    statusTask?.cancel()
    statusTask = Task { @MainActor [weak self] in
      guard let store = self?.store else { return }
      do {
        for try await status in store.observeQueryStatus(queryKey: key) {
          guard let self else { break }
          // While the local result is up, the count on screen is its own.
          if localFilter == nil { totalCount = status.totalCount }
          isCacheComplete = status.isComplete
          noteOrderStale(status, for: key)
        }
      } catch is CancellationError {
      } catch {
        Logger.shared.error("Query-status observation terminated: \(error)")
      }
    }
  }

  // MARK: - Stale order

  /// A document the list shows changed in a way that may move it. Re-sync the
  /// query's membership once the query's current writers are done, rather than
  /// cancelling them.
  private func noteOrderStale(_ status: QueryStatus, for key: QueryKey) {
    let previous = lastOrderMark
    lastOrderMark = (status.orderStale, status.orderGeneration)
    guard
      DocumentListFillTracking.resyncsMembershipForStaleOrder(
        wasStale: previous?.stale, isStale: status.orderStale,
        isNewMark: previous.map { $0.generation != status.orderGeneration } ?? false,
        isWidened: isWindowWidened),
      staleResyncTask == nil
    else { return }

    staleResyncTask = Task { @MainActor [weak self] in
      guard let store = self?.store else { return }
      // Whoever cancelled this task already replaced it.
      defer { if !Task.isCancelled { self?.staleResyncTask = nil } }
      // Until the order is clean: a mark can land while a pass is in flight,
      // and the observation ignores marks while this task runs.
      while true {
        await store.waitForQueryWriters(queryKey: key)
        let status = try? await store.queryStatus(queryKey: key)
        guard let self, !Task.isCancelled, queryKey == key, let status,
          let filter = source.filter,
          DocumentListFillTracking.resyncsMembershipAfterWriters(
            isStale: status.orderStale, isWidened: isWindowWidened)
        else { return }
        Logger.shared.info("Document list order went stale; re-syncing its membership")
        do {
          try await store.refreshDocumentQueryMembership(
            filter: filter, window: prefixLimit)
        } catch {
          // Not a load failure: the list keeps its rows and the next mark or
          // refresh retries.
          Logger.shared.error("Re-syncing a stale document list failed: \(error)")
          return
        }
      }
    }
  }

  /// The list observes more rows than a fill's first page writes.
  private var isWindowWidened: Bool { prefixLimit > initialLimit }

  private func teardown() {
    documentTask?.cancel()
    documentTask = nil
    staleResyncTask?.cancel()
    staleResyncTask = nil
    lastOrderMark = nil
    statusTask?.cancel()
    statusTask = nil
    completionTask?.cancel()
    completionTask = nil
    localAnswerTask?.cancel()
    localAnswerTask = nil
    localFilter = nil
    isEvaluatingLocally = false
    isLocalAnswerPending = false
    isServerUnreachable = false
    needsServer = false
    serverAnswered = false
    fill?.cancel()
    fill = nil
    queryKey = nil
    fillGeneration += 1
    inboxRemovalGeneration += 1
    removingInboxTags = []
    confirmedInboxTagRemovals = [:]
    fillError = nil
    isFollowingReplacement = false
    replacementStoppedShort = false
    isCacheComplete = false
    awaitingFill = false
  }

  // MARK: - Permissions / inbox helpers

  private func hasViewPermission() -> Bool {
    store.permissions.test(.view, for: .document)
  }

  /// Documents whose inbox-tag removal the cell shows as in progress. The
  /// cache only changes once the server confirms, so this covers the wait.
  private(set) var removingInboxTags: Set<UInt> = []

  /// Confirmed removals, by the tags removed. They stay in
  /// `removingInboxTags` until the list shows the document without them, which
  /// can arrive after the reply; clearing on the reply flashes the old tags.
  private var confirmedInboxTagRemovals: [UInt: Set<UInt>] = [:]

  /// Bumped by `teardown`, so a reply from before a server switch doesn't touch
  /// the state of a same-ID document on the new server.
  @ObservationIgnored private var inboxRemovalGeneration = 0

  func hasInboxTags(document: Document) -> Bool {
    document.tags.contains { store.tags[$0]?.isInboxTag == true }
  }

  // The swipe action stays available while pending, and the guard here
  // drops a second request: a swipe action whose content changes as the swipe
  // closes redraws its row out of place.
  func removeInboxTags(document: Document) async {
    guard hasInboxTags(document: document), !removingInboxTags.contains(document.id)
    else { return }
    let generation = inboxRemovalGeneration
    withAnimation { _ = removingInboxTags.insert(document.id) }
    // A failed update changes nothing locally, so the row simply stays put —
    // indistinguishable from the swipe having been ignored. Report it like the
    // other user-initiated writes on this list do.
    do {
      let updated = try await store.removeInboxTags(from: document)
      guard generation == inboxRemovalGeneration else { return }
      // The server decides which tags are inbox tags, so wait only for those
      // its reply no longer has.
      confirmedInboxTagRemovals[document.id] = Set(document.tags).subtracting(updated.tags)
      settleInboxTagRemovals(in: documents)
    } catch {
      guard generation == inboxRemovalGeneration else { return }
      withAnimation { _ = removingInboxTags.remove(document.id) }
      guard !error.isCancellationError else { return }
      Logger.shared.error("Removing inbox tags failed: \(error)")
      errorController.push(mutationError: error)
    }
  }

  private func settleInboxTagRemovals(in entries: [DocumentEntry]) {
    guard !confirmedInboxTagRemovals.isEmpty else { return }
    let shown = Dictionary(
      entries.compactMap(\.document).map { ($0.id, $0.tags) }, uniquingKeysWith: { a, _ in a })
    let settled = confirmedInboxTagRemovals.filter { id, removed in
      shown[id].map { removed.isDisjoint(with: $0) } ?? true
    }
    guard !settled.isEmpty else { return }
    for id in settled.keys {
      confirmedInboxTagRemovals[id] = nil
    }
    withAnimation { removingInboxTags.subtract(settled.keys) }
  }

  // MARK: - Thumbnail prefetch

  private func prefetchThumbnails(for entries: [DocumentEntry]) {
    // Skeletons have no thumbnail to fetch.
    let fresh = entries.compactMap(\.document).filter { prefetchedIds.insert($0.id).inserted }
    guard !fresh.isEmpty else { return }
    let requests = fresh.compactMap {
      try? store.thumbnailImageRequest(for: $0, processors: [.resize(width: 130)])
    }
    guard !requests.isEmpty else { return }
    updatePrefetcherIfNeeded()
    imagePrefetcher.startPrefetching(with: requests)
  }

  private func updatePrefetcherIfNeeded() {
    let pipeline = store.imagePipeline
    guard pipeline !== prefetchPipeline else { return }
    imagePrefetcher.stopPrefetching()
    prefetchPipeline = pipeline
    imagePrefetcher = ImagePrefetcher(pipeline: pipeline)
    imagePrefetcher.didComplete = {
      Logger.shared.debug("Thumbnail prefetching completed")
    }
  }
}
