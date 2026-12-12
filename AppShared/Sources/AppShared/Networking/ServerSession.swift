//
//  ServerSession.swift
//  AppShared
//
//  One configured server's networking life: its `CachingRepository`, its
//  in-flight sync, and the freshness stamp the scheduler throttles on.
//
//  This type exists to make the invariant **"at most one `CachingRepository`
//  per server executes at any time"** structural. Previously that was upheld by
//  convention: `DocumentStore` drove the active server, `SyncEngine` swept the
//  rest and skipped `activeConnectionId` to stay out of its way. Two independent
//  owners, coordinating through a key that mutates underneath them — which is
//  exactly how a server that went active mid-sweep could end up driven twice.
//  With one session per server, the coordination scope (`CachingRepository`'s
//  per-instance `activeFills`) and the ownership scope finally coincide.
//
//  The session is an imperative shell only. Every *decision* — which servers to
//  sync, in what order, whether the throttle has elapsed, whether a heavy fill
//  is allowed on this link — stays in the pure, unit-tested `DataModel.SyncPlan`,
//  because `AppShared` has no test target and anything moved in here stops being
//  covered.
//

import Common
import DataModel
import Foundation
import Networking
import Persistence
import os

@MainActor
@Observable
public final class ServerSession {
  /// Where this server stands. `needsAuth` is a *state*, not a branch in the
  /// scheduler: a config-synced-but-uncredentialed server is a normal session
  /// that simply has nothing it can do yet, and picks up the moment a token
  /// lands.
  public enum State: Equatable, Sendable {
    /// No repository built yet (nothing has asked this server to do anything).
    case idle
    /// Repository built; the server is usable.
    case ready
    /// No usable credential. No network call is attempted.
    case needsAuth
    /// The last attempt failed (offline, rejected token, …). Retried on the
    /// next trigger; the stamp is not advanced, so the throttle won't hide it.
    case failed
  }

  /// Where this session's repository comes from.
  private enum Source {
    /// Production: assembled from the server's stored connection through
    /// ``makeCachingRepository``, and rebuilt whenever that connection changes.
    /// Carries no `ConnectionManager`: the only thing a session used it for was
    /// flagging needs-auth, which is a column on the `server` row.
    case stored(database: Database, mode: ApiRepository.Mode)
    /// Previews and tests: handed in ready-made, and never rebuilt. This is what
    /// keeps "every store is driven by a session" true without dragging a
    /// `ConnectionManager` and a real connection record into a fixture — the
    /// alternative being a `DocumentStore.init(repository:)` escape hatch that
    /// would let production code bypass a server's owner too.
    case fixed(any Repository & CachingBackend)
  }

  public let serverID: UUID

  @ObservationIgnored private let source: Source

  /// Every sync step runs as background work here; see ``asBackgroundWork(_:)``.
  @ObservationIgnored private let suspension: DatabaseSuspensionController

  /// Writes this server's `sync_run` rows.
  @ObservationIgnored private let recorder: SyncRunRecorder

  /// The retained stack, together with the `Connection` it was assembled from.
  /// Only ever populated for ``Source/stored``.
  ///
  /// Retaining it is the point — a long-lived repository is what lets
  /// `activeFills` dedupe across sweeps instead of only within one. But the
  /// per-sweep rebuild it replaces picked up connection edits for free, so the
  /// `Connection` is kept alongside and compared on each use: a changed URL,
  /// token, identity or extra header rebuilds the stack. (`Connection` is
  /// `Equatable` over exactly the fields `makeCachingRepository` consumes.)
  ///
  /// This comparison is load-bearing for re-auth, and only works because
  /// `StoredConnection.token` reads the Keychain *live* on every access: a
  /// re-auth writes the new token to the Keychain without changing the
  /// `StoredConnection` record at all, so a session that compared records rather
  /// than `Connection`s would keep serving the rejected token forever. The same
  /// holds for `ConnectionsView.updateExtraHeaders`, which edits headers in
  /// place.
  @ObservationIgnored private var built:
    (connection: Connection, repository: any Repository & CachingBackend)?

  /// The build currently in flight, if any.
  ///
  /// `prepareRepository` has an `await` between "is `built` still good?" and
  /// committing the answer, so without this two callers could both miss the
  /// check and each construct a repository — one of which would be handed to
  /// its caller while the *other* sat in `built`. Two live repositories for one
  /// server is precisely the state this type exists to make unrepresentable,
  /// and deleting the engine's active-server guard is what made the race
  /// reachable: a sweep and an `activate` can now land on the same session.
  private let building = TaskSlot<any Repository & CachingBackend, any Error>()

  // In-flight work, one single-flight per phase.
  //
  // Per *phase* rather than one per session, because the two callers want
  // different things: the store drives phases individually (pull-to-refresh
  // wants the element sync back, not a full server sweep), while the scheduler
  // runs the composed sequence. Sharing the per-phase tasks is what lets both
  // callers hit the same session concurrently and coalesce — which in turn is
  // what let the engine's "skip the active server" guard go away, since there
  // is no longer a second owner to stay out of the way of.
  //
  // Join-or-start, retract-only-our-own and retire all live in `TaskSlot`,
  // which also publishes whether it is occupied — so ``isSyncing`` is derived
  // from the slots rather than mirrored into a stored flag. A slot cancels
  // whatever is still in it when it is released, which is what the session's
  // own `deinit` used to do by hand.
  private let syncSlot = TaskSlot<Void, Never>()
  private let elementSyncSlot = TaskSlot<Void, any Error>()
  private let reconcileSlot = TaskSlot<ReconcileResult, Never>()
  private let libraryFillSlot = TaskSlot<Bool, Never>()
  private let librarySeedSlot = TaskSlot<Bool, Never>()
  private let detailFillSlot = TaskSlot<Bool, Never>()
  // One per scope: a library fill that joined a kept-documents fill in flight
  // would skip the rest of the library.
  private let keptFileFillSlot = TaskSlot<Bool, Never>()
  private let libraryFileFillSlot = TaskSlot<Bool, Never>()
  private let keptContentFillSlot = TaskSlot<Bool, Never>()
  private let libraryContentFillSlot = TaskSlot<Bool, Never>()

  /// Whether any work is running for this server.
  ///
  /// Tracks the task slots rather than ``syncActivities``, because the activity
  /// list is a *progress* channel and answers a different question. It is
  /// legitimately empty between phases, and while a phase is in flight but has
  /// not yet reported its first checkpoint — the element sync clears its stage
  /// the moment it finishes, and the reconcile that follows is kicked detached,
  /// so there is a window in every pass where work is plainly running and
  /// nothing is being reported. Gating a control on "no stage is reporting"
  /// made the Offline & Sync screen's Sync now button flick back to enabled
  /// mid-pass.
  ///
  /// Not the repository build: that is not sync work, and never was part of
  /// this flag.
  public var isSyncing: Bool {
    syncSlot.isOccupied || elementSyncSlot.isOccupied || reconcileSlot.isOccupied
      || libraryFillSlot.isOccupied || librarySeedSlot.isOccupied || detailFillSlot.isOccupied
      || keptFileFillSlot.isOccupied || libraryFileFillSlot.isOccupied
      || keptContentFillSlot.isOccupied || libraryContentFillSlot.isOccupied
  }

  public private(set) var state: State = .idle

  /// The reconcile's 300 s sub-throttle, which keeps the active server's
  /// on-appear triggers off the wire. Bypassed by pull-to-refresh, by the
  /// scheduler (which has already applied its own, much longer throttle before
  /// asking), and by a heal owed after a lost cache write.
  ///
  /// Stamped on every attempt, deliberately: a server that fails every sweep
  /// must not refetch its whole live id set on each of the seventeen on-appear
  /// triggers. Distinct from `server_sync_state.last_refreshed_at` for exactly
  /// that reason.
  @ObservationIgnored private var reconcileGate = ReconcileGate(interval: 300)

  /// Whether an element sync is owed that has not started yet: a mutation's
  /// cache write failed, and an element sync already running may have fetched
  /// before the server accepted it.
  @ObservationIgnored private var elementHealOwed = false

  /// The process's file index and reclaim: the repository records downloads in
  /// it, and the reconcile asks it for a sweep. `nil` for a fixture, which
  /// caches no files.
  @ObservationIgnored private let contentReclaimer: ContentReclaimer?

  /// The app's library file downloads; the files step tops its window up.
  /// `nil` for a fixture, and in a process that does not own the session.
  @ObservationIgnored private let fileDownloader: LibraryFileDownloader?

  /// Which parts of this server's sync last failed, and how. Rendered on the
  /// Offline & Sync screen for the active server.
  ///
  /// Every phase reports into this, whoever started it, so an inactive
  /// server's failures show once it is switched to. What gets in is
  /// `SyncFailureClass`'s rule. In memory only: a relaunch runs a fresh pass,
  /// which re-records whatever is still broken.
  private var failureLedger = SyncFailureLedger()

  /// The current failures, in a fixed order; empty when every part of the last
  /// pass that ran succeeded.
  public var syncFailures: [SyncFailureLedger.Entry] { failureLedger.current }

  /// Every sync stage running right now *for this server*, in a fixed order;
  /// empty when idle. The Offline & Sync screen renders the active server's,
  /// through its store.
  ///
  /// A list rather than one "current" stage because they genuinely overlap: the
  /// store's `sync()` starts the reconcile in its own task and returns, so a
  /// reconcile is usually still running when the library fill begins. Publishing
  /// one of them meant whichever finished first blanked the screen to "Idle"
  /// while the other carried on — and, because progress is reported coarsely, it
  /// stayed blank until the survivor reached its next checkpoint.
  ///
  /// Living on the session rather than the store is what makes an *inactive*
  /// server's progress observable at all: the engine's sweeps used to report
  /// nowhere, because the only reporter belonged to the active server's store.
  public var syncActivities: [SyncActivity] {
    // The downloads outlive the step that queued them, so their row shows
    // for as long as the downloader has tasks in flight. The screen counts
    // them from the file index.
    let downloading = (fileDownloader?.inFlight[serverID] ?? 0) > 0
    return (Array(activeStages.values) + (downloading ? [SyncActivity(stage: .fileDownload)] : []))
      .sortedForDisplay
  }

  // One entry per sweep currently running. Keyed by stage because each sweep
  // owns exactly one, and because a sweep reporting "done" says only *that* —
  // it can't say which stage it was, so the key has to come from the call site.
  // Observed, so the derived list above tracks it without a stored mirror.
  private var activeStages: [SyncActivity.Stage: SyncActivity] = [:]

  /// The stages that reported and finished since the current pass began. A
  /// pass begins when a stage that already finished starts again.
  public private(set) var completedSyncStages: Set<SyncActivity.Stage> = []

  /// Fold one sweep's progress into the published activity. `nil` retires the
  /// stage; the list keeps showing whatever else is still running.
  private func report(_ activity: SyncActivity?, for stage: SyncActivity.Stage) {
    if let activity {
      if activeStages[stage] == nil, completedSyncStages.contains(stage) {
        completedSyncStages = []
      }
      activeStages[stage] = activity
    } else if activeStages.removeValue(forKey: stage) != nil {
      completedSyncStages.insert(stage)
    }
  }

  /// Record a failure at `site` and log it at the level the rule gives it.
  ///
  /// The single place a sync failure is logged, because only the ledger knows
  /// the consecutive count that escalates an unreachable server to `.error`.
  private func recordFailure(_ error: any Error, at site: SyncFailureSite) {
    // Classify before touching the ledger: any write to an observed property
    // repaints the Offline & Sync screen, and offline is the common case.
    let failureClass = SyncFailureClass(error)
    var level = failureClass.logLevel()
    var consecutive = 0
    if failureClass.isSurfaced {
      let outcome = failureLedger.recordFailure(
        error, at: site, message: Self.failureMessage(error))
      level = outcome.logLevel
      consecutive = outcome.consecutiveFailures
    }
    Logger.sync.log(
      level: level,
      "Sync \(site.rawValue, privacy: .public) failed for server \(self.serverID, privacy: .public) (\(consecutive, privacy: .public) in a row): \(error)"
    )
  }

  /// Record that `site` completed, clearing whatever failure it had.
  private func recordSuccess(at site: SyncFailureSite) {
    // Same reason as above for checking first.
    guard failureLedger[site] != nil else { return }
    failureLedger.recordSuccess(at: site)
    Logger.sync.notice(
      "Sync \(site.rawValue, privacy: .public) recovered for server \(self.serverID, privacy: .public)"
    )
  }

  /// Runs one sync step as background work for as long as it runs, so a step
  /// still running when the app leaves keeps the writer open on iOS's time, and
  /// one starting in the background opens it itself. Called inside each step's
  /// single-flight, so joined callers count once.
  private func asBackgroundWork<T>(
    _ body: @MainActor () async throws -> T
  ) async rethrows -> T {
    try await suspension.performBackgroundWork(body)
  }

  /// Write a freshness stamp. A failed write costs only the stamp — the next
  /// pass writes it again — so it is logged rather than recorded as a failure.
  private func persistStamp(_ name: String, _ write: () async throws -> Void) async {
    do {
      try await write()
    } catch {
      Logger.sync.error(
        "Writing \(name, privacy: .public) for server \(self.serverID, privacy: .public) failed: \(error)"
      )
    }
  }

  /// The reason shown on the Offline & Sync screen. For a connectivity failure
  /// the headline is the useful part ("Server not responding"); for anything
  /// else the headline is a generic "an error occurred" and the details carry
  /// the status code and the server's own message.
  private static func failureMessage(_ error: any Error) -> String {
    // The system's wording for this warns of an impostor server, which reads
    // as an attack when it is usually just the wrong network. See
    // `SyncFailureClass`.
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain,
      NSURLError(rawValue: nsError.code)?.isServerTrustFailure == true
    {
      return String(localized: .app(.requestErrorServerNotTrustedHint))
    }
    if let displayable = error as? any DisplayableError {
      if let request = error as? RequestError, request.isConnectivity {
        return displayable.message
      }
      return displayable.details ?? displayable.message
    }
    return (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
  }

  /// - Parameter suspension: The app's; without one the session's own only counts.
  public init(
    serverID: UUID,
    database: Database,
    mode: ApiRepository.Mode = Bundle.main.appConfiguration.mode,
    suspension: DatabaseSuspensionController? = nil,
    contentReclaimer: ContentReclaimer? = nil,
    fileDownloader: LibraryFileDownloader? = nil
  ) {
    self.serverID = serverID
    source = .stored(database: database, mode: mode)
    self.suspension = suspension ?? DatabaseSuspensionController()
    self.contentReclaimer = contentReclaimer
    self.fileDownloader = fileDownloader
    recorder = SyncRunRecorder(database: database, serverID: serverID)
  }

  /// A session around a repository that already exists, for previews and tests.
  /// It consults no connection record and never rebuilds: the repository it is
  /// handed is the one it keeps, so it is `.ready` from birth.
  public init(
    serverID: UUID,
    repository: any Repository & CachingBackend,
    suspension: DatabaseSuspensionController? = nil,
    contentReclaimer: ContentReclaimer? = nil,
    fileDownloader: LibraryFileDownloader? = nil
  ) {
    self.serverID = serverID
    source = .fixed(repository)
    self.suspension = suspension ?? DatabaseSuspensionController()
    self.contentReclaimer = contentReclaimer
    self.fileDownloader = fileDownloader
    recorder = SyncRunRecorder(database: repository.database, serverID: serverID)
    state = .ready
    adopt(repository)
  }

  /// Route the repository's lost cache writes to this session's heal.
  private func adopt(_ repository: any Repository & CachingBackend) {
    repository.onCacheWriteLost = { [weak self] in self?.heal($0) }
  }

  // MARK: - Repository access

  /// The live repository, or `nil` before anything has built it.
  private var current: (any Repository & CachingBackend)? {
    switch source {
    case .fixed(let repository): repository
    case .stored: built?.repository
    }
  }

  /// The server's repository, or `nil` before anything has built it.
  public var repository: (any Repository)? { current }

  /// The same instance seen as the cache-backed surface the sync sequence and
  /// the store's projections both drive.
  public var backend: (any CachingBackend)? { current }

  /// Build the stack, or hand back the retained one when it still matches
  /// `stored`. Assembly goes through ``makeCachingRepository`` so every server's
  /// layering is identical to the app shell's.
  ///
  /// Public because activating a store on this server has to *await* the build:
  /// the store publishes `repository` straight off the session, so a lazy build
  /// would leave it on `NullRepository` — projection detached — for the first
  /// render after every switch.
  @discardableResult
  public func prepareRepository(
    for stored: StoredConnection
  ) async throws -> any Repository & CachingBackend {
    switch source {
    case .fixed(let repository):
      return repository
    case .stored(let database, let mode):
      // At most one build in flight per session. A caller that arrives while
      // one is running waits for it and then re-evaluates, rather than starting
      // a second: it usually finds `built` already matching — the same
      // connection, so it gets the winner's repository for free — and otherwise
      // builds the next one itself against config read *after* the wait, so a
      // re-auth that landed mid-build isn't overwritten by a stale result.
      //
      // The failure of someone else's build is not this caller's to inherit;
      // it just means the slot is free and this caller tries for itself.
      await building.waitUntilIdle()

      let connection = try stored.connection
      if let built, built.connection == connection {
        return built.repository
      }
      if built != nil {
        Logger.sync.info(
          "Server \(stored.logLabel, privacy: .public) connection changed; rebuilding stack")
        // Everything still running belongs to the *outgoing* repository: the
        // phase tasks captured it by value when they started, so they would go
        // on writing through a stack built from credentials the server has
        // since rejected — and, worse, a follow-up `sync()` would *join* that
        // stale element task and report success without ever exercising the new
        // token. (`ConnectionsView.updateExtraHeaders` and re-auth both land
        // here.) The store used to cancel this on every repository swap; that
        // guard was doing two jobs and only the server-switch half became
        // unnecessary when sessions took ownership — a rebuild is the same
        // session, so this half still has to be done by hand.
        retirePhases()
        // What failed against the old connection says nothing about the new
        // one — an edited URL is exactly how "host not found" gets fixed.
        failureLedger.reset()
      }
      // No suspension between `waitUntilIdle` returning and this claim, so the
      // slot is empty here and this starts the build rather than joining one.
      let repository = try await building.joinOrStart {
        try await makeCachingRepository(
          for: stored, database: database, mode: mode,
          contentStore: self.contentReclaimer?.store, fileIndex: self.contentReclaimer)
      }
      adopt(repository)
      built = (connection, repository)
      return repository
    }
  }

  /// Cancel and clear every phase slot, leaving the composed ``sync`` slot
  /// alone.
  ///
  /// Deliberately not the composed slot: `runSync` calls `prepareRepository`
  /// *before* its own phases, so a rebuild discovered there would otherwise
  /// cancel the very task doing the discovering. Retiring the phases is enough
  /// — the composed pass then sees them fail out and ends on its own.
  private func retirePhases() {
    elementSyncSlot.retire()
    reconcileSlot.retire()
    libraryFillSlot.retire()
    librarySeedSlot.retire()
    detailFillSlot.retire()
    keptFileFillSlot.retire()
    libraryFileFillSlot.retire()
    keptContentFillSlot.retire()
    libraryContentFillSlot.retire()
  }

  /// Call off every step in flight, keeping the repository. Used when iOS's
  /// background time runs out; the next trigger starts afresh.
  public func cancelWork() {
    syncSlot.retire()
    retirePhases()
  }

  /// Call off the library's text fill, if one is in flight: the mode no longer
  /// keeps the texts. Not waited for, so the batch it is on may still be stored.
  public func cancelLibraryContentFill() {
    libraryContentFillSlot.retire()
  }

  /// Drop the retained stack. Used when the server row goes away — the row
  /// delete FK-cascades the cache, so there is nothing else to clean up.
  public func invalidate() {
    syncSlot.retire()
    retirePhases()
    built = nil
    state = .idle
  }

  // MARK: - Phases

  /// Run (or join) this server's element sync.
  ///
  /// Unthrottled by design: every on-appear trigger expects this to reach the
  /// network, and the single-flight — not a timer — is what keeps the launch
  /// flurry to one pass. Rethrows to *every* joined caller, so a user-initiated
  /// pull-to-refresh that lands on an in-flight background sync still sees the
  /// failure it needs to toast.
  public func syncElements() async throws {
    if elementSyncSlot.isOccupied {
      Logger.sync.debug("Joining in-flight element sync")
    }
    _ = try await elementSyncSlot.joinOrStart(ifIdle: {
      guard let backend = current else {
        // No repository yet (e.g. a store still on `NullRepository` before login).
        Logger.sync.info("Element sync skipped: session has no repository")
        return nil
      }
      elementHealOwed = false
      Logger.sync.debug("Starting element sync")
      return { [weak self] in
        guard let self else { return }
        try await asBackgroundWork {
          let row = await recorder.begin(.elements)
          // Recorded inside the single-flight, so a failure counts once however
          // many callers joined it. Permissions are recorded separately: their
          // failure isn't fatal, and must neither hide nor be hidden by the
          // element phase's outcome.
          var note: String?
          do {
            try await NetworkTransfer.$category.withValue(.sync) {
              try await backend.syncUISettings()
            }
            self.recordSuccess(at: .uiSettings)
          } catch {
            self.recordFailure(error, at: .uiSettings)
            note = "uiSettings: \(Self.failureMessage(error))"
          }
          do {
            try await NetworkTransfer.$category.withValue(.sync) {
              try await backend.syncElements { [weak self] in self?.report($0, for: .elementSync) }
            }
            self.recordSuccess(at: .elements)
            await recorder.end(row, note == nil ? .ok : .partial, message: note)
          } catch {
            if error.isCancellationError {
              await recorder.end(row, .cancelled, message: note)
            } else {
              self.recordFailure(error, at: .elements)
              await recorder.end(row, .failed, message: Self.failureMessage(error))
            }
            throw error
          }
        }
      }
    })
  }

  /// What one reconcile pass achieved.
  public struct ReconcileResult: Sendable {
    public var succeeded = 0
    public var failed = false
    public var cancelled = false

    /// Neither failed nor called off.
    public var isClean: Bool { !failed && !cancelled }
  }

  /// Throttled document reconcile: drop cached documents that no longer
  /// exist on the server, refetch those whose attributes differ from the
  /// server's, fold in the changed-metadata delta, rebuild
  /// saved-view membership, then collect query keys nothing can reach any more.
  /// Soft-fail throughout. `force` bypasses the 300 s sub-throttle.
  @discardableResult
  public func reconcileDocuments(force: Bool = false) async -> ReconcileResult {
    let result = await reconcileSlot.joinOrStart(ifIdle: {
      guard let backend = current else { return nil }
      // Consulted only when a pass would actually start — a joiner leaves the
      // stamp and an owed heal alone.
      guard reconcileGate.start(force: force) else { return nil }
      return { [weak self] in
        guard let self else { return ReconcileResult() }
        return await asBackgroundWork { await runReconcile(backend: backend) }
      }
    })
    return result ?? ReconcileResult()
  }

  private func runReconcile(backend: any CachingBackend) async -> ReconcileResult {
    report(SyncActivity(stage: .reconcile), for: .reconcile)
    defer { report(nil, for: .reconcile) }
    let row = await recorder.begin(.reconcile)
    var failedSweeps = 0
    var firstFailure: String?

    // Each sweep carries its own catch. The delete sweep is the most
    // failure-prone of the three — it lists every document of the server —
    // and under one shared `do` its failure took the freshness delta *and* the
    // membership rebuild down with it, so a single flaky request cost the whole
    // reconcile. Cancellation is the exception: it means the pass as a whole is
    // unwanted, so it stops the remaining sweeps instead of being stepped over.
    var result = ReconcileResult()
    var keptChanges = 0
    var differingRows = 0
    func sweep(_ site: SyncFailureSite, _ body: () async throws -> Void) async {
      guard !result.cancelled else { return }
      do {
        try await body()
        // The chokepoint for a whole family of bugs: a sweep whose *last*
        // `await` swallowed cancellation — `try?` on a bookkeeping write, an
        // unstructured task that doesn't inherit it — returns normally, and
        // without this that would be indistinguishable from having finished.
        // The sweeps close their own windows too; this is the backstop that
        // catches the next one before it is found.
        try Task.checkCancellation()
        result.succeeded += 1
        recordSuccess(at: site)
      } catch {
        guard !error.isCancellationError else {
          Logger.sync.debug("Reconcile cancelled during \(site.rawValue, privacy: .public)")
          result.cancelled = true
          return
        }
        // Still a failed pass for the throttle whatever its class — an offline
        // sweep refreshed nothing — but only a surfaced one reaches the screen.
        recordFailure(error, at: site)
        result.failed = true
        failedSweeps += 1
        if firstFailure == nil {
          firstFailure = "\(site.rawValue): \(Self.failureMessage(error))"
        }
      }
    }

    // The document sweep first (deletes and attributes changed without a new
    // `modified`: correctness), then the changed-metadata
    // delta (freshness),
    // then what is kept offline, then the saved-view membership
    // sweep (so newly-matched docs — now landed at detail by the delta — appear
    // in every offline list). The membership sweep is a no-op unless *Entire
    // library* is enabled; the others run in every mode.
    //
    // The query-key GC goes last, in both modes: it drops the lists nothing
    // reaches any more, after the membership sweep has rewritten the ones that
    // stay.
    await NetworkTransfer.$category.withValue(.reconcile) {
      await sweep(.deletions) {
        differingRows = try await backend.reconcileDocumentIDs { [weak self] in
          self?.report($0 ?? SyncActivity(stage: .reconcile), for: .reconcile)
        }
      }
      await sweep(.changes) {
        try await backend.reconcileDocumentChanges { [weak self] in
          // The delta finishing doesn't end the reconcile — the membership
          // sweep runs after it — so fall back to the bare stage.
          self?.report($0 ?? SyncActivity(stage: .reconcile), for: .reconcile)
        }
      }
      // The view sweeps report which view they are on; in between, the bare
      // stage.
      let viewProgress: SyncProgressReporter = { [weak self] in
        self?.report($0 ?? SyncActivity(stage: .reconcile), for: .reconcile)
      }
      await sweep(.keptOffline) {
        keptChanges = try await backend.reconcileKeptOffline(progress: viewProgress)
      }
      report(SyncActivity(stage: .reconcile), for: .reconcile)
      await sweep(.membership) {
        try await backend.reconcileSavedViewMembership(progress: viewProgress)
      }
      report(SyncActivity(stage: .reconcile), for: .reconcile)
      await sweep(.reachability) { try await backend.collectUnreachableQueries() }
    }

    // A kept document that just got its row back, or a kept view's new member,
    // has a `modified` to download against now; the planned files phase would
    // only reach it on the next pass. Each task carries the server's network
    // policy, so this queues nothing the link forbids. Texts are plain requests
    // without that policy, so they wait for the planned files phase.
    if !result.cancelled, keptChanges > 0 {
      _ = await fillFiles(scope: .keptOffline)
    }

    // File reclaim last, and outside the transfer category: it touches no
    // network. After the delete sweep on purpose — a document deleted above
    // loses its downloaded file in the same pass rather than a pass later.
    // The reclaimer is process-wide and throttles itself, so every server's
    // reconcile may ask and only the first in an hour sweeps.
    //
    // Deliberately not a `sweep`: reclamation is bookkeeping, not freshness, so
    // it neither advances the "something refreshed" count nor marks the pass
    // failed. Nothing the user sees depends on it having run.
    if !result.cancelled, let contentReclaimer,
      let report = await contentReclaimer.runIfDue(reason: .afterReconcile),
      report.removedFiles > 0
    {
      Logger.sync.info(
        "Reclaimed \(report.removedFiles, privacy: .public) document files (\(report.removedBytes, privacy: .public) bytes)"
      )
    }

    // A pass in which *something* refreshed counts, so one flaky sweep doesn't
    // erase the ones that worked. A cancelled pass stamps nothing — it didn't
    // finish, it was called off. The stamp backs "Last refreshed" and the
    // scheduler's throttle and stalest-first order.
    if result.succeeded > 0, !result.cancelled {
      await persistStamp("last refreshed") {
        try await backend.database.setLastRefreshedAt(Date(), serverID: backend.serverID)
      }
    }
    // The run's record carries how many rows the document sweep refetched for
    // differing attributes, beside the first failure.
    let notes = [firstFailure, differingRows > 0 ? "\(differingRows) rows differed" : nil]
      .compactMap { $0 }
    await recorder.end(
      row, result.cancelled ? .cancelled : result.failed ? .failed : .ok,
      message: notes.isEmpty ? nil : notes.joined(separator: "; "),
      succeeded: result.succeeded, failed: failedSweeps)
    return result
  }

  /// Proactive *Entire library* fill, gated by the server's own mode. Soft-fail
  /// (offline-tolerant). `force` ignores the freshness marker (e.g. the user
  /// just enabled the setting).
  ///
  /// Returns whether the pass finished — `true` also when there was legitimately
  /// nothing to do, `false` only when it errored or was called off. The composed
  /// sequence needs that distinction to decide whether the server is fully
  /// synced; the store's callers discard it.
  @discardableResult
  public func fillLibrary(force: Bool = false) async -> Bool {
    // No network gate here: whether this link may carry a fill is the planner's
    // call, expressed by including `.fill` in the phase set. What remains is the
    // server's own mode, which is a property of the server, not the decision.
    guard let backend = current, backend.offlineBrowsingMode == .entireLibrary
    else {
      // Left *Entire library*: a fill failure from before says nothing now.
      recordSuccess(at: .libraryFill)
      return true
    }

    // Join an in-flight fill rather than starting a second pass over the same
    // queries. `force` is not lost by joining: a fill only runs at all when the
    // coverage marker is stale or forced, so one is already doing the work.
    return await libraryFillSlot.joinOrStart { [weak self] in
      guard let self else { return false }
      return await asBackgroundWork { [weak self] in
        let row = await self?.recorder.begin(.libraryFill)
        do {
          try await NetworkTransfer.$category.withValue(.fill) {
            try await backend.fillLibrary(force: force) { self?.report($0, for: .libraryFill) }
          }
          // `true` here is what tells `runSync` the pass completed; a cancellation
          // swallowed on the fill's last `await` must not reach it as one.
          try Task.checkCancellation()
          self?.recordSuccess(at: .libraryFill)
          await self?.recorder.end(row, .ok)
          return true
        } catch is CancellationError {
          Logger.sync.debug("Proactive library fill cancelled")
          await self?.recorder.end(row, .cancelled)
          return false
        } catch {
          self?.recordFailure(error, at: .libraryFill)
          await self?.recorder.end(row, .failed, message: Self.failureMessage(error))
          return false
        }
      }
    }
  }

  /// One-time metadata seed, in either offline mode: see
  /// `CachingBackend.seedLibrary`. Recorded on the library-fill site, which a
  /// later fill clears, since the fill pages the same list. Returns whether
  /// the pass finished, like ``fillLibrary(force:)``.
  @discardableResult
  public func seedLibrary() async -> Bool {
    guard let backend = current else { return true }
    // Its own slot: joining an in-flight *Entire library* fill would be fine
    // for the seed, but a fill that joined a seed would skip the saved views.
    return await librarySeedSlot.joinOrStart { [weak self] in
      guard let self else { return false }
      return await asBackgroundWork { [weak self] in
        let row = await self?.recorder.begin(.libraryFill)
        do {
          try await NetworkTransfer.$category.withValue(.fill) {
            try await backend.seedLibrary { self?.report($0, for: .libraryFill) }
          }
          try Task.checkCancellation()
          self?.recordSuccess(at: .libraryFill)
          await self?.recorder.end(row, .ok)
          return true
        } catch is CancellationError {
          Logger.sync.debug("Library seed cancelled")
          await self?.recorder.end(row, .cancelled)
          return false
        } catch {
          self?.recordFailure(error, at: .libraryFill)
          await self?.recorder.end(row, .failed, message: Self.failureMessage(error))
          return false
        }
      }
    }
  }

  /// Proactive document files: top the downloader's window up with this
  /// server's missing archives, the whole library in *Entire library* and the
  /// documents kept offline otherwise. Returns at once; the downloads run on
  /// the background session and refill the window themselves. `true` also
  /// when there is nothing to queue; `false` when it errored or was called
  /// off.
  @discardableResult
  public func fillFiles(scope: LibraryFileScope) async -> Bool {
    guard current != nil, let fileDownloader else {
      recordSuccess(at: .fileFill)
      return true
    }
    let serverID = serverID
    let slot =
      switch scope {
      case .library: libraryFileFillSlot
      case .keptOffline: keptFileFillSlot
      }
    return await slot.joinOrStart { [weak self] in
      guard let self else { return false }
      return await asBackgroundWork { [weak self] in
        let row = await self?.recorder.begin(.fileFill)
        do {
          let outcome = try await fileDownloader.refill(serverID: serverID, scope: scope)
          try Task.checkCancellation()
          self?.recordSuccess(at: .fileFill)
          switch outcome {
          case .queued(let count):
            await self?.recorder.end(row, .ok, succeeded: count)
          case .complete:
            await self?.recorder.end(row, .ok)
          case .pausedLowStorage:
            await self?.recorder.end(row, .partial, message: "low storage")
          }
          return true
        } catch is CancellationError {
          await self?.recorder.end(row, .cancelled)
          return false
        } catch {
          self?.recordFailure(error, at: .fileFill)
          await self?.recorder.end(row, .failed, message: Self.failureMessage(error))
          return false
        }
      }
    }
  }

  /// The files of documents the user just kept, queued at once and on any
  /// link: see ``LibraryFileDownloader/queueNow(serverID:documentIDs:)``. Not
  /// in ``fillFiles(scope:)``'s single-flight: joining a refill would drop these
  /// documents.
  public func queueFiles(documentIDs: Set<UInt>) async {
    guard current != nil, let fileDownloader else { return }
    let serverID = serverID
    await asBackgroundWork {
      let row = await recorder.begin(.fileFill)
      do {
        let outcome = try await fileDownloader.queueNow(
          serverID: serverID, documentIDs: documentIDs)
        recordSuccess(at: .fileFill)
        switch outcome {
        case .queued(let count):
          await recorder.end(row, .ok, succeeded: count)
        case .complete:
          await recorder.end(row, .ok)
        case .pausedLowStorage:
          await recorder.end(row, .partial, message: "low storage")
        }
      } catch is CancellationError {
        await recorder.end(row, .cancelled)
      } catch {
        recordFailure(error, at: .fileFill)
        await recorder.end(row, .failed, message: Self.failureMessage(error))
      }
    }
  }

  /// Proactive document texts, for the documents in `scope`. Runs to the end
  /// unless free space falls below the floor.
  /// `true` also when there is nothing to fetch or it stopped for space;
  /// `false` when it errored or was called off.
  @discardableResult
  public func fillContents(scope: LibraryFileScope) async -> Bool {
    guard let backend = current, let store = contentReclaimer?.store else {
      recordSuccess(at: .contentFill)
      return true
    }
    let slot =
      switch scope {
      case .library: libraryContentFillSlot
      case .keptOffline: keptContentFillSlot
      }
    return await slot.joinOrStart { [weak self] in
      guard let self else { return false }
      return await asBackgroundWork { [weak self] in
        let row = await self?.recorder.begin(.contentFill)
        let root = store.root
        do {
          let outcome = try await backend.fillContents(
            scope: scope,
            progress: { self?.report($0, for: .contentFill) },
            hasRoom: {
              (LibraryFileDownloader.volumeCapacity(of: root) ?? .max)
                >= StoragePolicy.libraryDownloadFreeSpaceFloorBytes
            })
          try Task.checkCancellation()
          if let failure = outcome.failure {
            self?.recordFailure(failure, at: .contentFill)
            await self?.recorder.end(
              row, .failed, message: Self.failureMessage(failure), failed: outcome.failed)
          } else if outcome.lowStorage {
            await self?.recorder.end(row, .partial, message: "low storage", failed: outcome.failed)
          } else if outcome.failed == 0 {
            self?.recordSuccess(at: .contentFill)
            await self?.recorder.end(row, .ok, failed: 0)
          } else {
            await self?.recorder.end(row, .partial, failed: outcome.failed)
          }
          return true
        } catch is CancellationError {
          await self?.recorder.end(row, .cancelled)
          return false
        } catch {
          self?.recordFailure(error, at: .contentFill)
          await self?.recorder.end(row, .failed, message: Self.failureMessage(error))
          return false
        }
      }
    }
  }

  /// A download the downloader reported failed, into this server's ledger.
  func recordFileDownloadFailure(_ error: any Error) {
    recordFailure(error, at: .fileFill)
  }

  /// Proactive *Entire library* per-document detail fill (notes + file
  /// metadata). Run after ``fillLibrary(force:)`` so the document rows
  /// to walk are already on disk. Idempotent and resumable (driven off what's
  /// still missing), so it needs no `force`. Soft-fail.
  @discardableResult
  public func fillDocumentDetails() async -> Bool {
    guard let backend = current else {
      recordSuccess(at: .detailFill)
      return true
    }
    return await detailFillSlot.joinOrStart { [weak self] in
      guard let self else { return false }
      return await asBackgroundWork { [weak self] in
        let row = await self?.recorder.begin(.detailFill)
        do {
          let outcome = try await NetworkTransfer.$category.withValue(.fill) {
            try await backend.fillDocumentDetails { self?.report($0, for: .detailFill) }
          }
          // As in `fillLibrary`: `true` is a claim the pass finished.
          try Task.checkCancellation()
          // Failures that aren't surfaced (offline, 403) say nothing new, so
          // they leave an existing entry as it is.
          if let failure = outcome.failure {
            self?.recordFailure(failure, at: .detailFill)
            await self?.recorder.end(
              row, .failed, message: Self.failureMessage(failure), failed: outcome.failed)
          } else if outcome.failed == 0 {
            self?.recordSuccess(at: .detailFill)
            await self?.recorder.end(row, .ok, failed: 0)
          } else {
            await self?.recorder.end(row, .partial, failed: outcome.failed)
          }
          return true
        } catch is CancellationError {
          Logger.sync.debug("Proactive detail fill cancelled")
          await self?.recorder.end(row, .cancelled)
          return false
        } catch {
          self?.recordFailure(error, at: .detailFill)
          await self?.recorder.end(row, .failed, message: Self.failureMessage(error))
          return false
        }
      }
    }
  }

  // MARK: - Cache heal

  /// Bring the cache up to a change the server accepted but the cache write
  /// missed, by running the pass that already fetches it: the reconcile for
  /// documents and notes (the delta refreshes an edit, the deletion sweep
  /// drops a delete), the element sync for elements and UI settings.
  ///
  /// Starts now, bypassing the reconcile throttle. A pass already in flight is
  /// joined, then followed by a fresh one if no pass has started since the heal
  /// was owed: the joined pass may have read the server before the change.
  ///
  /// No retry beyond that: if the database is still failing, the heal fails too
  /// and the cache stays behind until a later pass succeeds.
  private func heal(_ kind: CacheHeal) {
    Logger.sync.notice(
      "Healing \(String(describing: kind), privacy: .public) cache for server \(self.serverID, privacy: .public)"
    )
    // The tasks inherit the run context from here.
    SyncRunContext.$current.withValue(SyncRunContext(trigger: .heal)) {
      switch kind {
      case .documents:
        reconcileGate.oweHeal()
        Task { [weak self] in
          await self?.reconcileDocuments()
          guard self?.reconcileGate.isHealOwed == true else { return }
          await self?.reconcileDocuments()
        }
      case .elements:
        elementHealOwed = true
        // Failures are recorded and logged inside `syncElements`.
        Task { [weak self] in
          try? await self?.syncElements()
          guard self?.elementHealOwed == true else { return }
          try? await self?.syncElements()
        }
      }
    }
  }

  // MARK: - Composed sequence

  /// Run (or join) this server's full sync pass.
  ///
  /// The sequence is the one the active path has always run — element sync, the
  /// three reconcile sweeps, then the proactive fills — and is now the only copy
  /// of it. Nothing throws out: a per-server failure (offline, a rethrown 401)
  /// is this server's problem alone and must never affect its siblings.
  ///
  /// Which phases to run is `SyncPlan`'s decision, not this type's — the
  /// session receives a decision, never the inputs to one — and the order they
  /// run in is `SyncPhases`'s, not either party's.
  public func sync(stored: StoredConnection, phases: SyncPhases) async {
    await syncSlot.joinOrStart { [weak self] in
      guard let self else { return }
      await asBackgroundWork { await runSync(stored: stored, phases: phases) }
    }
  }

  /// Degrade to per-server needs-auth without a network call: deterministic and
  /// cheap, and the next trigger picks the server up once a token lands. The 401
  /// path stays a backstop for a token the server rejects.
  public func markNeedsAuth(_ stored: StoredConnection) {
    guard case .stored(let database, _) = source else { return }
    Logger.sync.info(
      "Server \(stored.logLabel, privacy: .public) uncredentialed; marking needs-auth (no sync)")
    state = .needsAuth
    // Straight to the column, like the 401 path in `NeedsAuthRepository`: the
    // `ConnectionManager` rebuilds its in-memory set from the observer, so it
    // does not need telling — and the session stays free of it.
    do {
      try database.setNeedsAuth(true, forConnection: serverID)
    } catch {
      Logger.sync.error("Needs-auth write failed: \(error)")
    }
  }

  private func runSync(stored: StoredConnection, phases: SyncPhases) async {
    Logger.sync.info(
      "Syncing server \(stored.logLabel, privacy: .public) (phases: \(phases.ordered.count))")
    let connectionRow = await recorder.begin(.connection)
    do {
      _ = try await prepareRepository(for: stored)
    } catch {
      guard !error.isCancellationError else {
        Logger.sync.debug("Sync cancelled for \(stored.logLabel, privacy: .public)")
        await recorder.end(connectionRow, .cancelled)
        return
      }
      state = .failed
      recordFailure(error, at: .connection)
      await recorder.end(connectionRow, .failed, message: Self.failureMessage(error))
      return
    }
    recordSuccess(at: .connection)
    await recorder.end(connectionRow, .ok)
    state = .ready

    do {

      // Walk the phases in `SyncPhases`'s canonical order, so the executor
      // cannot run one before something it depends on even if a future planner
      // hands them over in a different shape.
      var reconcile = ReconcileResult()
      var filled = true
      for phase in phases.ordered {
        // A pass called off mid-phase must not start the next one: that phase's
        // slot would begin a fresh, uncancelled task.
        try Task.checkCancellation()
        switch phase {
        case .elements:
          try await syncElements()
        case .reconcile:
          // The scheduler applied its own, much longer throttle before asking,
          // so the reconcile's 300 s sub-throttle — which exists to keep the
          // *active* server's on-appear flurry off the wire — must not veto it.
          reconcile = await reconcileDocuments(force: true)
        case .seed:
          guard !reconcile.cancelled else { continue }
          filled = await seedLibrary() && filled
        case .fill:
          // A reconcile that was called off means the pass as a whole is
          // unwanted; don't start paging the library behind it.
          guard !reconcile.cancelled else { continue }
          filled = await fillLibrary(force: false)
        case .keptContents:
          guard !reconcile.cancelled else { continue }
          filled = await fillContents(scope: .keptOffline) && filled
        case .libraryContents:
          guard !reconcile.cancelled else { continue }
          filled = await fillContents(scope: .library) && filled
        case .details:
          guard !reconcile.cancelled else { continue }
          filled = await fillDocumentDetails() && filled
        case .keptFiles:
          guard !reconcile.cancelled else { continue }
          filled = await fillFiles(scope: .keptOffline) && filled
        case .libraryFiles:
          guard !reconcile.cancelled else { continue }
          filled = await fillFiles(scope: .library) && filled
        }
      }

      guard reconcile.isClean, filled else {
        Logger.sync.info(
          "Server \(stored.logLabel, privacy: .public) partially synced")
        return
      }
      Logger.sync.info("Server \(stored.logLabel, privacy: .public) synced")
    } catch {
      // A pass retired by a rebuild (or by the caller going away) was called
      // off, not failed: leaving `state` alone keeps a connection edit from
      // showing the server as broken, and the next trigger picks it up.
      guard !error.isCancellationError else {
        Logger.sync.debug(
          "Sync cancelled for \(stored.logLabel, privacy: .public)")
        return
      }
      state = .failed
      // Only the element sync throws out of the phase loop, and it has already
      // recorded and logged the failure.
      Logger.sync.info(
        "Sync pass stopped for \(stored.logLabel, privacy: .public) (suppressed): \(error)")
    }
  }
}
