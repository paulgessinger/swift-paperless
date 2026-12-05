//
//  ConnectionManager.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 25.03.23.
//

import AuthenticationServices
import Common
import CryptoKit
import DataModel
import Foundation
import Networking
import Persistence
import os

/// How the user signed in to a server. The raw values are stored with the
/// connection and sent as the health ping's `auth`.
public enum ConnectionAuthMethod: String, Codable, Equatable, Sendable, CaseIterable {
  case password
  case token
  case sso
  /// No credentials: the server needs no authentication.
  case none
}

public struct StoredConnection: Equatable, Identifiable, Sendable {
  public var id: UUID = .init()
  public var url: URL
  public var extraHeaders: [Connection.HeaderValue]
  public var user: User
  public var identity: String?
  public var friendlyName: String? = nil
  public var offlineBrowsingMode: OfflineBrowsingMode = .recentlyBrowsed
  /// Whether this server's *proactive* sweeps may run on a metered link.
  public var syncOverCellular: Bool = false
  /// The server's versions as last probed, which seed its repository so
  /// activation needs no network. `nil` until a probe has succeeded.
  public var knownVersions: BackendVersions? = nil
  /// How the user last signed in, or `nil` for connections that predate
  /// recording it.
  public var authMethod: ConnectionAuthMethod? = nil

  public init(
    id: UUID = .init(),
    url: URL,
    extraHeaders: [Connection.HeaderValue],
    user: User,
    identity: String? = nil,
    friendlyName: String? = nil,
    offlineBrowsingMode: OfflineBrowsingMode = .recentlyBrowsed,
    syncOverCellular: Bool = false,
    knownVersions: BackendVersions? = nil,
    authMethod: ConnectionAuthMethod? = nil
  ) {
    self.id = id
    self.url = url
    self.extraHeaders = extraHeaders
    self.user = user
    self.identity = identity
    self.friendlyName = friendlyName
    self.offlineBrowsingMode = offlineBrowsingMode
    self.syncOverCellular = syncOverCellular
    self.knownVersions = knownVersions
    self.authMethod = authMethod
  }

  /// The token from the server's keychain item, read live on every access so
  /// a re-auth (which writes the item, not the row) takes effect at once.
  public var token: String? {
    get throws { try token(in: .shared) }
  }

  public func token(in keychain: ServerKeychain) throws(Keychain.KeychainError) -> String? {
    try keychain.token(for: ServerKeychain.key(for: self))
  }

  /// Writes the server's keychain item: `token` and this connection's fields.
  public func setToken(_ token: String, in keychain: ServerKeychain = .shared)
    throws(Keychain.KeychainError)
  {
    Logger.api.debug("Saving token to keychain for \(user.username) \(url.absoluteString)")
    try keychain.save(ServerKeychainPayload(stored: self, token: token))
  }

  public var connection: Connection {
    get throws { try connection(in: .shared) }
  }

  public func connection(in keychain: ServerKeychain) throws -> Connection {
    try Connection(
      url: url, token: token(in: keychain), extraHeaders: extraHeaders,
      identityName: identity, serverID: id)
  }

  public var fullLabel: String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      Logger.api.error("Valid stored connection's URL could not be decomposed")
      return "\(user.username)@\(url)"
    }
    components.user = user.username
    guard let urlString = components.url?.absoluteString else {
      Logger.api.error("Decomposed URL could not be reformed")
      return "\(user.username)@\(url)"
    }
    return urlString
  }

  public var label: String {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      Logger.api.error("Valid stored connection's URL could not be decomposed")
      return "\(user.username)@\(url)"
    }

    guard var urlString = components.host else {
      return "\(user.username)@\(url)"
    }

    if components.path != "" {
      if urlString.last != "/", components.path.first != "/" {
        urlString += "/"
      }
      urlString += "\(components.path)"
    }
    return "\(user.username)@\(urlString)"
  }

  public var shortLabel: String {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      Logger.api.error("Valid stored connection's URL could not be decomposed")
      return "\(user.username)@\(url)"
    }
    guard var urlString = components.host else {
      return "\(user.username)@\(url)"
    }

    if let scheme = components.scheme {
      urlString = "\(scheme)://\(urlString)"
    }

    if let port = components.port, port != 80, port != 443 {
      urlString = "\(urlString):\(port)"
    }

    if components.path != "" {
      if urlString.last != "/", components.path.first != "/" {
        urlString += "/"
      }
      urlString += "\(components.path)"
    }
    return urlString
  }

  public var redactedLabel: String {
    #if DEBUG
      return fullLabel
    #else
      let pid = ProcessInfo.processInfo.processIdentifier

      guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        Logger.api.error("Valid stored connection's URL could not be decomposed")
        return "<unavailable>"
      }

      let userHash = SHA256.hash(data: "\(pid)\(user.username)".data(using: .utf8)!).compactMap {
        String(format: "%02x", $0)
      }.joined().prefix(8)
      let urlHash = SHA256.hash(data: "\(pid)\(url)".data(using: .utf8)!).compactMap {
        String(format: "%02x", $0)
      }.joined().prefix(8)

      components.user = "user-\(userHash)"
      components.host = "\(urlHash).example.com"
      guard let result = components.url else {
        Logger.api.error("Decomposed URL could not be reformed")
        return "<unavailable>"
      }

      return result.absoluteString
    #endif
  }

  /// A log-friendly identifier: the server's friendly name (falling back to the
  /// privacy-aware ``redactedLabel`` when it has none) alongside its UUID, so
  /// multi-server sync logs say *which* server without a lookup. Safe to log
  /// `.public` — ``redactedLabel`` self-redacts in release.
  public var logLabel: String {
    let name = friendlyName.flatMap { $0.isEmpty ? nil : $0 } ?? redactedLabel
    return "\(name) [\(id.uuidString)]"
  }
}

@MainActor
@Observable
public final class ConnectionManager {
  private struct PreviewLaunchArguments {
    let mode: Bool?
    let url: String?
    let token: String?

    var effectiveMode: Bool? {
      if let mode {
        return mode
      }
      if url != nil || token != nil {
        return true
      }
      return nil
    }

    static func parse(_ args: [String]) -> PreviewLaunchArguments? {
      var mode: Bool? = nil
      var url: String? = nil
      var token: String? = nil
      var index = 0

      while index < args.count {
        let arg = args[index]
        switch arg {
        case "--preview-mode":
          mode = true
        case "--preview-url":
          if index + 1 < args.count {
            url = args[index + 1]
            index += 1
          }
        case "--preview-token":
          if index + 1 < args.count {
            token = args[index + 1]
            index += 1
          }
        default:
          if arg.hasPrefix("--preview-mode=") {
            let value = String(arg.dropFirst("--preview-mode=".count))
            let lowercased = value.lowercased()
            mode = !(lowercased == "0" || lowercased == "false" || lowercased == "no")
          } else if arg.hasPrefix("--preview-url=") {
            url = String(arg.dropFirst("--preview-url=".count))
          } else if arg.hasPrefix("--preview-token=") {
            token = String(arg.dropFirst("--preview-token=".count))
          }
        }
        index += 1
      }

      if mode == nil && url == nil && token == nil {
        return nil
      }
      return PreviewLaunchArguments(mode: mode, url: url, token: token)
    }
  }

  public enum Event: Sendable {
    case connectionChange(animated: Bool)
    case logout
  }

  public let events = Broadcaster<Event>()

  @ObservationIgnored
  private let previewArguments: PreviewLaunchArguments?
  public let previewMode: Bool

  @ObservationIgnored
  private let database: Database
  @ObservationIgnored
  private var observationTask: Task<Void, Never>?

  /// Where the servers' tokens live.
  @ObservationIgnored
  public let serverKeychain: ServerKeychain

  /// Whether this process reconciles the keychain with the server table. Only
  /// the app does: the Share Extension only reads.
  @ObservationIgnored
  private let reconcilesKeychain: Bool

  /// Records that every server once had a keychain payload. Per install.
  @ObservationIgnored
  private let keychainDefaults: UserDefaults

  /// - Parameters:
  ///   - serverKeychain: where tokens are read and written.
  ///   - reconcilesKeychain: whether to run ``syncWithKeychain()`` here, at
  ///     init, so the first frame sees servers synced from other devices.
  ///   - keychainDefaults: where the keychain migration's progress is kept.
  public init(
    database: Database, previewMode: Bool? = nil, serverKeychain: ServerKeychain = .shared,
    reconcilesKeychain: Bool = false, keychainDefaults: UserDefaults = .standard
  ) {
    self.database = database
    self.serverKeychain = serverKeychain
    self.reconcilesKeychain = reconcilesKeychain
    self.keychainDefaults = keychainDefaults
    let previewArguments = PreviewLaunchArguments.parse(ProcessInfo.processInfo.arguments)
    self.previewArguments = previewArguments
    if let previewMode {
      self.previewMode = previewMode
    } else if let previewMode = previewArguments?.effectiveMode {
      self.previewMode = previewMode
    } else {
      self.previewMode = false
    }

    // Activation reads the token from the keychain, and cached documents
    // reference their server's row, so the preview connection needs both.
    if self.previewMode {
      do {
        // Local only: a screenshot run must not reach the user's iCloud Keychain.
        if let token = previewArguments?.token {
          try serverKeychain.save(
            ServerKeychainPayload(stored: previewStoredConnection, token: token),
            synchronizable: false)
        }
        try database.upsertConnection(previewStoredConnection.toRecord(needsAuth: false))
      } catch {
        Logger.api.error("Could not store the preview connection: \(error)")
      }
    }

    // Synchronous bootstrap read so SwiftUI body sees the cache populated
    // before the first frame. Subsequent updates come via the observer.
    do {
      let records = try database.allConnections()
      applyHydrate(records: records)
    } catch {
      Logger.shared.fault("Initial connection hydrate failed: \(error)")
    }

    if reconcilesKeychain {
      syncWithKeychain()
    }

    // The observer is the *authoritative* writer of the in-memory dict, but
    // not the only one: mutators apply their change eagerly so the very next
    // synchronous read sees it, and the observer reconciles a tick later.
    // `applyHydrate` is equality-guarded, so the reconcile is a no-op unless
    // the DB actually disagrees with what the mutator assumed.
    //
    // The observation's own first value is consumed like any other rather
    // than discarded as "already applied by the bootstrap read above": a
    // write landing between that read and the observation's initial fetch is
    // baked into the first value, and dropping it would hide that write until
    // something else touched the table.
    let stream = database.observeConnections()
    observationTask = Task { [weak self] in
      do {
        for try await records in stream {
          self?.applyHydrate(records: records)
        }
      } catch {
        Logger.api.error("Server observation terminated: \(error)")
      }
    }
  }

  deinit {
    observationTask?.cancel()
  }

  /// In-memory cache of connection rows.
  ///
  /// Mutators write the DB first, then apply their own change here eagerly so
  /// callers that read back synchronously (e.g. `login` → `setActiveConnection`
  /// → `refreshConnection`) don't race the observer. ``applyHydrate(records:)``
  /// — driven by the bootstrap read at init and by the `ValueObservation` task
  /// that follows it — is authoritative and reconciles this dict against the
  /// table; being equality-guarded, it is a no-op when the eager write already
  /// matched.
  public private(set) var connections: [UUID: StoredConnection] = [:]

  /// Active server pointer.
  ///
  /// Stays in app-group `UserDefaults` rather than moving into the DB so the
  /// Share Extension picks up active-server changes through UserDefaults' free
  /// cross-process syncing. The "dangling pointer after row delete" case is
  /// handled in ``applyHydrate(records:)`` and ``logout(animated:)``.
  ///
  /// A property wrapper cannot sit on an `@Observable`-tracked property at all:
  /// the macro rewrites `x` into computed accessors over generated storage named
  /// `_x`, which collides with the wrapper's own `_x` and fails to compile with
  /// *"ambiguous reference to member '_x'"*. So the wrapper keeps the storage,
  /// `@ObservationIgnored` keeps the macro off it, and the public property is
  /// hand-written using the same `access` / `withMutation` pair the macro would
  /// have generated.
  ///
  /// Note the key path is the **public** ``activeConnectionId``, not the private
  /// storage: the registrar has to be keyed on what callers actually read, or
  /// observers would never be notified.
  @ObservationIgnored
  @UserDefaultsBacked("ActiveConnectionId", storage: .group)
  private var _activeConnectionId: UUID? = nil

  public var activeConnectionId: UUID? {
    get {
      access(keyPath: \.activeConnectionId)
      return _activeConnectionId
    }
    set {
      withMutation(keyPath: \.activeConnectionId) {
        _activeConnectionId = newValue
      }
    }
  }

  /// Per-connection "needs auth" set. Hydrated from the `needs_auth` column;
  /// kept as a Set<UUID> here so the existing banner / lock-badge
  /// `.onChange(of: needsAuthIds)` watchers keep firing without touching the
  /// SwiftUI sites in this commit.
  public private(set) var needsAuthIds: Set<UUID> = []

  /// Each server's keychain payload, the source of its extra headers. A
  /// `nil` value records a read that found none (or failed), so a hydrate
  /// costs no keychain read for a server it has seen.
  ///
  /// Refreshed wholesale by ``syncWithKeychain()`` (launch and foreground, in
  /// the app) and per server by this type's own writes; a cache miss is read
  /// on demand, which is how the Share Extension fills it. So an edit made in
  /// another process or on another device shows here after the next pass.
  @ObservationIgnored
  private var keychainPayloads: [UUID: ServerKeychainPayload?] = [:]

  private func keychainPayload(for record: ConnectionRecord) -> ServerKeychainPayload? {
    if let cached = keychainPayloads[record.id] { return cached }
    let payload: ServerKeychainPayload?
    do {
      payload = try serverKeychain.payload(for: ServerKeychain.key(for: record))
    } catch {
      Logger.api.notice("Could not read a server's keychain item: \(error)")
      payload = nil
    }
    keychainPayloads[record.id] = .some(payload)
    return payload
  }

  /// Re-reads the server's keychain item, after something outside this type
  /// wrote it (a re-auth's `setToken`).
  public func reloadKeychainItem(for id: UUID) {
    keychainPayloads[id] = nil
    do {
      applyHydrate(records: try database.allConnections())
    } catch {
      Logger.api.error("Re-reading servers failed: \(error)")
    }
  }

  /// `stored` as a row. The headers column stays empty once the keychain
  /// holds the headers; until then it is their only copy.
  private func record(for stored: StoredConnection) -> ConnectionRecord {
    var record = stored.toRecord(needsAuth: needsAuthIds.contains(stored.id))
    if case .some(.some) = keychainPayloads[stored.id] {
      record.extraHeaders = []
    }
    return record
  }

  /// Apply a fresh snapshot of records to the in-memory dict and the
  /// needs-auth set. Called by both the bootstrap read and the observer.
  /// Equality-guarded so `objectWillChange` only fires on real changes.
  ///
  /// Extra headers come from the server's keychain payload, falling back to
  /// the row's column when there is none.
  private func applyHydrate(records: [ConnectionRecord]) {
    var dict: [UUID: StoredConnection] = [:]
    var needsAuth: Set<UUID> = []
    for record in records {
      var stored = StoredConnection(record: record)
      if let payload = keychainPayload(for: record) {
        stored.extraHeaders = payload.headerValues
      }
      dict[record.id] = stored
      if record.needsAuth { needsAuth.insert(record.id) }
    }
    if dict != connections { connections = dict }
    if needsAuth != needsAuthIds { needsAuthIds = needsAuth }

    // Dangling-pointer fixup: if a row was deleted (e.g. by logout, or
    // eventually by a cross-process delete after foreground refresh) and
    // the active pointer still names it, advance to whatever else exists
    // or clear. Cheap Swift check — no FK cascade needed.
    if let activeId = activeConnectionId, dict[activeId] == nil {
      activeConnectionId = Self.successor(in: dict)?.id
    }
  }

  /// Which connection to fall back to when the active one disappears.
  ///
  /// Dictionary iteration order isn't stable, so `values.first` would pick a
  /// different server run to run once more than one is configured. Order by
  /// the label the user sees, with the id as a tie-break.
  private static func successor(in dict: [UUID: StoredConnection]) -> StoredConnection? {
    dict.values.min { ($0.label, $0.id.uuidString) < ($1.label, $1.id.uuidString) }
  }

  public func needsAuth(for id: UUID) -> Bool {
    needsAuthIds.contains(id)
  }

  public func markNeedsAuth(for id: UUID) {
    guard !needsAuthIds.contains(id) else { return }
    Logger.api.info(
      "Marking connection \(id, privacy: .private(mask: .hash)) as needing re-authentication")
    do {
      try database.setNeedsAuth(true, forConnection: id)
    } catch {
      Logger.api.error("markNeedsAuth DB write failed: \(error)")
    }
  }

  public func clearNeedsAuth(for id: UUID) {
    guard needsAuthIds.contains(id) else { return }
    Logger.api.info(
      "Clearing needs-auth state for connection \(id, privacy: .private(mask: .hash))")
    do {
      try database.setNeedsAuth(false, forConnection: id)
    } catch {
      Logger.api.error("clearNeedsAuth DB write failed: \(error)")
    }
  }

  // Set by the connection-status banner when the user taps "re-authenticate";
  // the app shell observes this and presents `ReauthSheet`. Decoupled from
  // `needsAuthIds` so the banner can show without auto-presenting a sheet —
  // user consent stays explicit.
  public var reauthRequested: UUID? = nil

  public func requestReauth(for id: UUID) {
    Logger.api.info(
      "Requesting re-auth UI for connection \(id, privacy: .private(mask: .hash))")
    reauthRequested = id
  }

  public func cancelReauthRequest() {
    reauthRequested = nil
  }

  public func setActiveConnection(id: UUID, animated: Bool = true) {
    activeConnectionId = id
    events.emit(.connectionChange(animated: animated))
  }

  public func isServerUnique(_ url: URL) -> Bool {
    let allUrls = connections.values.map(\.url.absoluteString)
    let url = url.absoluteString
    return allUrls.reduce(0) { $1 == url ? $0 + 1 : $0 } == 1
  }

  public var connection: Connection? {
    // @TODO: Downgrade these logs back to debug
    Logger.api.info("Making connection object")

    if previewMode {
      Logger.api.info("Running in preview mode")
      let urlString =
        previewArguments?.url
        ?? "https://paperless.example.com/api/"
      let token =
        previewArguments?.token
        ?? "pseudo-token-that-will-not-work"

      let url = URL(string: urlString)!
      return Connection(
        url: url,
        token: token,
        extraHeaders: [], identityName: nil)
    }

    guard let activeConnectionId, let storedConnection = connections[activeConnectionId] else {
      return nil
    }
    Logger.api.info(
      "Have valid multi-server connection info: \(storedConnection.redactedLabel, privacy: .public)"
    )
    do {
      return try storedConnection.connection(in: serverKeychain)
    } catch {
      Logger.api.error(
        "Getting connection from stored connection: \(storedConnection.redactedLabel, privacy: .public)"
      )
      return nil
    }
  }

  private static let previewConnectionID = UUID(
    uuidString: "00000000-0000-0000-0000-0000000000AA")!

  private var previewStoredConnection: StoredConnection {
    let urlString =
      previewArguments?.url
      ?? "https://paperless.example.com/api/"
    return StoredConnection(
      id: Self.previewConnectionID,
      url: URL(string: urlString)!,
      extraHeaders: [],
      user: User(id: 1, isSuperUser: true, username: "paperless"))
  }

  public var storedConnection: StoredConnection? {
    if previewMode {
      Logger.api.info("Running in preview mode")
      return previewStoredConnection
    }

    guard let activeConnectionId, let stored = connections[activeConnectionId] else {
      return nil
    }
    return stored
  }

  /// Store a connection and make it active.
  ///
  /// Throws if the row can't be persisted. Unlike the other mutators this one
  /// can't just log and carry on: a login that doesn't survive to the next
  /// launch is worse than no login, and the user needs to be told rather than
  /// left looking at a button that did nothing.
  ///
  /// A row with the same URL and username is updated rather than duplicated:
  /// the keychain holds one item per URL + username, and keychain sync may
  /// already have created the row from another device's item. Its local
  /// settings are kept.
  public func login(_ connection: StoredConnection) throws {
    var connection = connection
    let key = ServerKeychain.key(for: connection)
    if let existing = connections.values.first(where: {
      $0.id != connection.id && ServerKeychain.key(for: $0) == key
    }) {
      connection.id = existing.id
      connection.offlineBrowsingMode = existing.offlineBrowsingMode
      connection.syncOverCellular = existing.syncOverCellular
    }
    Logger.api.info(
      "Performing login for connection with ID \(connection.id, privacy: .private(mask: .hash))")
    // The item has to exist before the row: once the keychain migration has
    // run, a row without one reads as removed on another device.
    if !previewMode {
      try serverKeychain.update(
        key, initial: { ServerKeychainPayload(stored: connection, token: nil) }
      ) { payload in
        payload = ServerKeychainPayload(stored: connection, token: payload.token)
      }
      keychainPayloads[connection.id] = .some(try serverKeychain.payload(for: key))
    }
    needsAuthIds.remove(connection.id)
    try database.upsertConnection(record(for: connection))
    // Eager, so the upcoming setActiveConnection → connectionChange →
    // refreshConnection sees the row immediately rather than a tick later
    // when the observer fires.
    connections[connection.id] = connection
    setActiveConnection(id: connection.id, animated: false)
  }

  /// Deletes the keychain item a sign-in wrote for `stored` when no server
  /// uses it, so keychain sync does not turn it into a server.
  public func discardUnclaimedCredentials(for stored: StoredConnection) {
    let key = ServerKeychain.key(for: stored)
    guard !connections.values.contains(where: { ServerKeychain.key(for: $0) == key }) else {
      return
    }
    do {
      try serverKeychain.remove(key)
    } catch {
      Logger.api.error("Could not discard unclaimed credentials: \(error)")
    }
  }

  public func setExtraHeaders(_ headers: [Connection.HeaderValue]) {
    guard let activeConnectionId, var stored = connections[activeConnectionId] else {
      Logger.api.warning("Tried to set extra headers but have no active connection (?)")
      return
    }
    Logger.api.trace("Updating extra headers in \(stored.id)")
    stored.extraHeaders = headers
    // The keychain is the headers' home. If it refuses the write, the row's
    // column keeps the edit and the next keychain pass moves it over.
    do {
      try writeKeychainPayload(for: stored)
    } catch {
      Logger.api.error("setExtraHeaders keychain write failed: \(error)")
      keychainPayloads[stored.id] = .some(nil)
    }
    do {
      try database.upsertConnection(record(for: stored))
    } catch {
      Logger.api.error("setExtraHeaders DB write failed: \(error)")
    }
    // Eager, like every other mutator: the edit takes effect for this session
    // even if it didn't reach disk, rather than the UI silently reverting.
    connections[stored.id] = stored
  }

  /// The active server's offline browsing mode (per-server config). Defaults to
  /// `.recentlyBrowsed` when there's no active connection.
  public var activeOfflineBrowsingMode: OfflineBrowsingMode {
    guard let activeConnectionId, let stored = connections[activeConnectionId] else {
      return .recentlyBrowsed
    }
    return stored.offlineBrowsingMode
  }

  /// Whether the active server may run its proactive sweeps on a metered link.
  /// `false` without an active connection, matching the conservative default.
  public var activeSyncOverCellular: Bool {
    guard let activeConnectionId, let stored = connections[activeConnectionId] else {
      return false
    }
    return stored.syncOverCellular
  }

  public func setSyncOverCellular(_ enabled: Bool) {
    guard let activeConnectionId, var stored = connections[activeConnectionId] else {
      Logger.api.warning("Tried to set sync-over-cellular but have no active connection")
      return
    }
    guard stored.syncOverCellular != enabled else { return }
    stored.syncOverCellular = enabled
    connections[activeConnectionId] = stored
    do {
      try database.upsertConnection(record(for: stored))
    } catch {
      Logger.api.error("setSyncOverCellular DB write failed: \(error)")
    }
  }

  /// Called after a downgrade's reset landed, with the server and the mode it
  /// left, for what lives outside the database: its downloads and files.
  public var onDowngrade: (@MainActor (UUID, OfflineBrowsingMode) async -> Void)?

  public func setOfflineBrowsingMode(_ mode: OfflineBrowsingMode) {
    guard let activeConnectionId, var stored = connections[activeConnectionId] else {
      Logger.api.warning("Tried to set offline browsing mode but have no active connection")
      return
    }
    let previousMode = stored.offlineBrowsingMode
    guard previousMode != mode else { return }
    Logger.api.info("Updating offline browsing mode on connection \(stored.id) to \(mode.rawValue)")
    stored.offlineBrowsingMode = mode
    // Write through to the in-memory dict immediately so the UI (and the
    // CachingRepository's live record read) see it without waiting for the
    // observeConnections tick.
    connections[activeConnectionId] = stored
    var persisted = true
    do {
      try database.upsertConnection(record(for: stored))
    } catch {
      persisted = false
      Logger.api.error("setOfflineBrowsingMode DB write failed: \(error)")
    }

    // Only reset once the new mode is actually on disk: the pass that follows
    // evicts what the mode kept, which is not something to run for a switch
    // that is undone by the next launch.
    if persisted,
      previousMode.keepsLibraryContents && !mode.keepsLibraryContents
        || previousMode.keepsLibraryFiles && !mode.keepsLibraryFiles
    {
      runDowngradeGC(serverID: stored.id, from: previousMode)
    }
  }

  /// After a downgrade: reset the *Entire library* fill state if that is the
  /// mode left (`resetAfterDowngrade`), then let `onDowngrade` run the budget
  /// pass that trims what is evictable now.
  ///
  /// Off the main actor because this is reached from a Settings picker
  /// binding. `Database` is `Sendable`, so a detached task is enough.
  private func runDowngradeGC(serverID: UUID, from previousMode: OfflineBrowsingMode) {
    let database = database
    let onDowngrade = onDowngrade
    Task.detached(priority: .utility) {
      do {
        if previousMode == .entireLibrary {
          try await database.resetAfterDowngrade(serverID: serverID)
        }
        await onDowngrade?(serverID, previousMode)
      } catch {
        Logger.api.error("Downgrade GC failed: \(error)")
      }
    }
  }

  /// Records how the user signed in to the connection `id`, after a re-auth.
  public func setAuthMethod(_ method: ConnectionAuthMethod, for id: UUID) {
    guard var stored = connections[id], stored.authMethod != method else { return }
    stored.authMethod = method
    connections[id] = stored
    updateKeychainPayload(for: stored)
    do {
      try database.upsertConnection(record(for: stored))
    } catch {
      Logger.api.error("setAuthMethod DB write failed: \(error)")
    }
  }

  public func setFriendlyName(_ name: String?) {
    guard let activeConnectionId, var stored = connections[activeConnectionId] else {
      Logger.api.warning("Tried to set friendly name but have no active connection")
      return
    }
    let normalized = name?.trimmingCharacters(in: .whitespacesAndNewlines)
    let value = (normalized?.isEmpty ?? true) ? nil : normalized
    if stored.friendlyName == value {
      return
    }
    Logger.api.info("Updating friendly name on connection \(stored.id)")
    stored.friendlyName = value
    updateKeychainPayload(for: stored)
    do {
      try database.upsertConnection(record(for: stored))
    } catch {
      Logger.api.error("setFriendlyName DB write failed: \(error)")
    }
    connections[stored.id] = stored
  }

  /// Writes `stored`'s headers, name and sign-in method into its keychain
  /// payload, keeping the token.
  private func writeKeychainPayload(for stored: StoredConnection) throws(Keychain.KeychainError) {
    guard !previewMode else { return }
    let key = ServerKeychain.key(for: stored)
    try serverKeychain.update(key, initial: { ServerKeychainPayload(stored: stored, token: nil) }) {
      $0.extraHeaders = ServerKeychainPayload.headers(stored.extraHeaders)
      $0.friendlyName = stored.friendlyName
      $0.authMethod = stored.authMethod?.rawValue
    }
    keychainPayloads[stored.id] = .some(try serverKeychain.payload(for: key))
  }

  /// ``writeKeychainPayload(for:)`` for fields the row also holds, where a
  /// failure costs nothing but the copy other devices see.
  private func updateKeychainPayload(for stored: StoredConnection) {
    do {
      try writeKeychainPayload(for: stored)
    } catch {
      Logger.api.error("Keychain payload update failed: \(error)")
    }
  }

  /// Removes the active server, here and, with keychain sync on, on the
  /// user's other devices: its synced keychain item goes, and their next
  /// keychain pass removes the server too.
  public func logout(animated: Bool) {
    Logger.api.info("Requested logout from current server")

    guard let activeConnectionId, let storedConnection = connections[activeConnectionId] else {
      activeConnectionId = nil
      events.emit(.logout)
      return
    }
    Logger.api.info("Have active connection \(storedConnection.redactedLabel, privacy: .public)")
    let key = ServerKeychain.key(for: storedConnection)
    let shared = connections.values.contains {
      $0.id != activeConnectionId && ServerKeychain.key(for: $0) == key
    }
    if !shared, !previewMode {
      do {
        try serverKeychain.remove(key)
      } catch {
        Logger.api.error("logout keychain delete failed: \(error)")
      }
    }
    removeConnection(id: activeConnectionId, animated: animated)
  }

  /// Deletes the row and moves the active pointer off it.
  private func removeConnection(id: UUID, animated: Bool) {
    Logger.api.info("Clearing connection with ID \(id)")
    // No clearNeedsAuth() here — it would UPDATE a row this DELETE removes.
    do {
      // Deleting the server row also drops its offline_browsing_mode and
      // cascade-clears its document cache + sync state.
      try database.deleteConnection(id: id)
    } catch {
      Logger.api.error("Server row delete failed: \(error)")
    }
    connections.removeValue(forKey: id)
    needsAuthIds.remove(id)
    guard activeConnectionId == id else { return }
    if let newConn = Self.successor(in: connections) {
      Logger.api.info("Setting connection to \(newConn.id)")
      setActiveConnection(id: newConn.id, animated: animated)
    } else {
      Logger.api.info("Setting active connection to nil")
      activeConnectionId = nil
      events.emit(.logout)
    }
  }

  // MARK: - Keychain sync

  /// Set once a reconcile pass left every server with a keychain payload.
  static let keychainMigrationKey = "serverKeychainMigrationVersion"
  static let keychainMigrationVersion = 1

  var isKeychainMigrated: Bool {
    keychainDefaults.integer(forKey: Self.keychainMigrationKey) >= Self.keychainMigrationVersion
  }

  /// Reconciles the servers' keychain items with the server table: see
  /// ``ServerKeychain/reconcile(records:pruneMissing:)``. Then, with sync on,
  /// adds a row for each synced server this device lacks (default local
  /// settings, no client identity), and removes the rows whose items were
  /// deleted on another device. With no active server, the first one
  /// discovered becomes active.
  ///
  /// Removal only starts once every server has had a payload on this install,
  /// so a server that never had a keychain item isn't mistaken for one
  /// removed elsewhere, and only on a definite "not found": a keychain that
  /// can't be read skips the whole pass.
  ///
  /// Synchronous and on the main actor, so it is ordered with every other
  /// mutator here and the launch call lands before the first frame. Skipped
  /// in preview mode. Idempotent: the app calls it at launch and on every
  /// return to the foreground, since iCloud Keychain posts no change
  /// notification. Matching is by URL + username, so a server is never added
  /// twice.
  public func syncWithKeychain() {
    guard !previewMode else { return }
    let records: [ConnectionRecord]
    do {
      records = try database.allConnections()
    } catch {
      Logger.api.error("Keychain sync could not read the servers: \(error)")
      return
    }

    let pruneMissing = serverKeychain.isSyncEnabled && isKeychainMigrated
    let result: ServerKeychainReconciliation
    do {
      result = try serverKeychain.reconcile(records: records, pruneMissing: pruneMissing)
    } catch {
      Logger.api.notice("Keychain sync skipped, keychain unavailable: \(error)")
      return
    }

    if !isKeychainMigrated, result.isComplete(for: records) {
      Logger.api.notice("Every server has a keychain payload")
      keychainDefaults.set(Self.keychainMigrationVersion, forKey: Self.keychainMigrationKey)
    }

    keychainPayloads = result.payloads.mapValues { .some($0) }
    // The payloads were read back, so the column's copy can go.
    for record in records where !record.extraHeaders.isEmpty && result.payloads[record.id] != nil {
      do {
        try database.clearExtraHeaders(forConnection: record.id)
        Logger.api.notice(
          "Moved a server's extra headers to the keychain \(record.id, privacy: .private(mask: .hash))"
        )
      } catch {
        Logger.api.error("Could not clear moved extra headers: \(error)")
      }
    }

    for id in result.removed {
      Logger.api.notice(
        "Server \(id, privacy: .private(mask: .hash)) was removed on another device")
      removeConnection(id: id, animated: false)
    }

    var added: [UUID] = []
    for payload in result.discovered {
      let id = UUID()
      do {
        try database.upsertConnection(Self.record(discovered: payload, id: id))
        keychainPayloads[id] = .some(payload)
        added.append(id)
        Logger.api.notice(
          "Added server \(id, privacy: .private(mask: .hash)) from iCloud Keychain")
      } catch {
        Logger.api.error("Could not add a server from iCloud Keychain: \(error)")
      }
    }

    // Also picks up header edits made on other devices.
    do {
      applyHydrate(records: try database.allConnections())
    } catch {
      Logger.api.error("Re-reading servers after keychain sync failed: \(error)")
    }
    if !added.isEmpty, activeConnectionId == nil, let first = Self.successor(in: connections) {
      setActiveConnection(id: first.id, animated: false)
    }
  }

  /// The row for a server found in the synced keychain.
  static func record(discovered payload: ServerKeychainPayload, id: UUID) -> ConnectionRecord {
    ConnectionRecord(
      id: id,
      url: payload.url,
      friendlyName: payload.friendlyName,
      user: ConnectionRecord.StoredUser(
        id: payload.userID, isSuperUser: payload.isSuperUser, username: payload.username,
        groups: payload.groups),
      authMethod: payload.authMethod)
  }

  /// Debug seam: write the stored connections back out in the pre-database
  /// `UserDefaults` format the v2 migration imports from.
  ///
  /// Without this the database wipe in the corruption-recovery UI can't be
  /// exercised on a build that has only ever stored connections in GRDB —
  /// there is no legacy payload left to restore from, so a wipe just drops
  /// every server. Exporting first makes the wipe a round trip.
  ///
  /// Tokens are untouched; they live in the keychain, not in either store.
  ///
  /// - Returns: how many connections were written.
  @discardableResult
  public func exportConnectionsToLegacyStorage() throws -> Int {
    let count = try database.exportConnectionsToLegacyUserDefaults()
    Logger.api.notice(
      "Exported \(count, privacy: .public) connection(s) to legacy UserDefaults storage")
    return count
  }
}
