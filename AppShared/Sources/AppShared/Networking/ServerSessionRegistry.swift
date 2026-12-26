//
//  ServerSessionRegistry.swift
//  AppShared
//
//  Owns exactly one ``ServerSession`` per configured server, for the lifetime of
//  that server's row.
//
//  Session *lifetime* and sync *scheduling* are different jobs, and keeping them
//  in one type is what let `SyncEngine` grow into an owner as well as a
//  scheduler. The registry answers "which servers exist, and what is each one's
//  session"; `SyncEngine` answers "which of them should sync now, in what
//  order". Neither needs the other's state.
//
//  The registry is the **sole** observer of `manager.connections` for session
//  lifecycle. It has to be: it maintains a second map keyed by the same UUIDs,
//  and two independent observers of the same table would drift apart exactly the
//  way the previous two repository owners did.
//
//  `ConnectionManager` deliberately stays *below* this type — `NeedsAuthRepository`
//  already depends on it, so a registry-aware `ConnectionManager` would close a
//  dependency cycle.
//

import Common
import DataModel
import Foundation
import Networking
import Persistence
import os

@MainActor
@Observable
public final class ServerSessionRegistry {
  @ObservationIgnored private let database: Database
  @ObservationIgnored private let manager: ConnectionManager
  @ObservationIgnored private let mode: ApiRepository.Mode
  @ObservationIgnored private let suspension: DatabaseSuspensionController?
  /// The process's file index and reclaim, handed to every session.
  @ObservationIgnored public let contentReclaimer: ContentReclaimer?
  /// The app's library file downloads, shared by every session; `nil` in a
  /// process that does not own the background session.
  @ObservationIgnored public let fileDownloader: LibraryFileDownloader?

  /// Called with the ids of servers whose rows just vanished. Lifecycle only:
  /// the cache rows cascaded with the row, this is for what lives outside the
  /// database.
  @ObservationIgnored public var onServersRemoved: (@MainActor (Set<UUID>) -> Void)?

  /// One session per known server. Observable so a screen can show every
  /// server's state, not just the active one's.
  public private(set) var sessions: [UUID: ServerSession] = [:]

  /// The configured servers, as of the last observation tick.
  ///
  /// Published rather than pushed: a scheduler that wants to react to a new
  /// server observes this like any other state, instead of the registry holding
  /// a callback into it. The registry still makes no *policy* decision — whether
  /// a new server is synced immediately, and whether the active one is excluded,
  /// is `SyncPlan`'s call, not lifecycle's.
  public private(set) var serverIDs: Set<UUID> = []

  @ObservationIgnored private var observationTask: Task<Void, Never>?

  public init(
    database: Database,
    manager: ConnectionManager,
    mode: ApiRepository.Mode = Bundle.main.appConfiguration.mode,
    suspension: DatabaseSuspensionController? = nil,
    contentReclaimer: ContentReclaimer? = nil,
    fileDownloader: LibraryFileDownloader? = nil
  ) {
    self.database = database
    self.manager = manager
    self.mode = mode
    self.suspension = suspension
    self.contentReclaimer = contentReclaimer
    self.fileDownloader = fileDownloader
    // A failed download lands in its server's ledger, like a failed step.
    fileDownloader?.onFailure = { [weak self] serverID, error in
      guard let self, sessions[serverID] != nil || serverIDs.contains(serverID) else { return }
      session(for: serverID).recordFileDownloadFailure(error)
    }
  }

  deinit {
    observationTask?.cancel()
  }

  /// Whether nothing cached from the servers is kept on the device.
  public var keepsCacheInMemory: Bool { database.keepsCacheInMemory }

  // MARK: - Lifecycle

  /// Begin observing the `server` table (via `manager.connections`, its sole
  /// projection), creating and dropping sessions as rows come and go.
  ///
  /// Wired to the *observation* rather than the "Add server" UI action, so a
  /// Stage-12 UBKVS `server` upsert flows through the same path for free.
  public func start() {
    guard observationTask == nil else { return }
    // Seed with the current set so the first tick reports no spurious additions;
    // servers present at launch are handled by the caller's explicit sweep.
    serverIDs = Set(manager.connections.keys)
    observationTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        withObservationTracking {
          _ = self?.manager.connections.keys
        } onChange: {
          continuation.yield()
          continuation.finish()
        }
        self?.handleConnectionsChanged()
        for await _ in stream { break }
      }
    }
  }

  private func handleConnectionsChanged() {
    let current = Set(manager.connections.keys)
    // A vanished row has already FK-cascaded its whole cache, so there is no
    // cache work here — just stop and release the session.
    let removed = serverIDs.subtracting(current)
    for id in removed {
      sessions.removeValue(forKey: id)?.invalidate()
      Logger.sync.info("Server row removed; dropped its session")
    }
    if !removed.isEmpty {
      onServersRemoved?(removed)
    }
    if serverIDs != current {
      serverIDs = current
    }
  }

  // MARK: - Access

  /// The server's session, created on first request.
  ///
  /// Creation is cheap: a session assembles no repository until something
  /// actually asks it to sync, so holding one per configured server costs
  /// nothing for servers that stay idle.
  public func session(for id: UUID) -> ServerSession {
    if let existing = sessions[id] {
      return existing
    }
    let session = ServerSession(
      serverID: id, database: database, mode: mode, suspension: suspension,
      contentReclaimer: contentReclaimer, fileDownloader: fileDownloader)
    sessions[id] = session
    return session
  }

  /// Call off every session's steps in flight.
  public func cancelAllWork() {
    for session in sessions.values {
      session.cancelWork()
    }
  }

  /// Every server's last refresh, for the scheduler's throttle and order.
  /// Servers that have never refreshed are absent rather than distant-past.
  ///
  /// Read from the database rather than from the sessions: it covers servers
  /// with no session yet, which after a launch is all of them.
  public func lastRefreshes() async -> [UUID: Date] {
    do {
      return try await database.lastRefreshes()
    } catch {
      // Nothing throttled is the safe reading: every server syncs.
      Logger.sync.error("Reading last refreshes failed: \(error)")
      return [:]
    }
  }
}
