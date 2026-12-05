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
    try keychain.token(url: url, username: user.username)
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

/// A sign-in that the server accepted, before anything is stored: the
/// connection and the token it issued.
public struct ValidatedLogin: Sendable {
  public var stored: StoredConnection
  public var token: String?

  public init(stored: StoredConnection, token: String?) {
    self.stored = stored
    self.token = token
  }
}

/// Why removing a server, or its saved login, didn't happen.
public enum ServerRemovalError: Error {
  case keychain(Keychain.KeychainError)
}

/// Why turning iCloud Keychain sync on or off didn't happen.
public enum KeychainSyncSwitchError: Error {
  /// Not every server could be copied to this device and read back.
  case incomplete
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

  /// Whether this process writes the keychain in passes, and discovers
  /// servers. Only the app does: the Share Extension only reads.
  @ObservationIgnored
  private let reconcilesKeychain: Bool

  /// - Parameters:
  ///   - serverKeychain: where tokens are read and written.
  ///   - reconcilesKeychain: whether this process runs ``syncWithKeychain()``
  ///     and discovers servers at init, so the first frame sees servers synced
  ///     from other devices.
  public init(
    database: Database, previewMode: Bool? = nil, serverKeychain: ServerKeychain = .shared,
    reconcilesKeychain: Bool = false
  ) {
    self.database = database
    self.serverKeychain = serverKeychain
    self.reconcilesKeychain = reconcilesKeychain
    isKeychainSyncEnabled = serverKeychain.mode == .synced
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
          let stored = previewStoredConnection
          try serverKeychain.writeVerified(
            ServerKeychainPayload(token: token), key: ServerKeychain.key(for: stored),
            synchronizable: false)
        }
        try database.upsertConnection(previewStoredConnection.toRecord(needsAuth: false))
      } catch {
        Logger.api.error("Could not store the preview connection: \(error)")
      }
    }

    // One read-only keychain snapshot, synchronous so the first frame sees
    // the servers' headers and any server synced from another device. The
    // pass that writes runs off the main actor right after.
    if !self.previewMode {
      let outcome = ServerKeychain.runPass(
        keychain: serverKeychain, database: database, writes: false,
        discover: reconcilesKeychain)
      keychainPayloads = outcome.payloads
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
  /// handled in ``applyHydrate(records:)`` and ``removeFromThisDevice(animated:)``.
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
  /// Filled at init by the launch snapshot, replaced by each keychain pass
  /// (launch and foreground, in the app) and per server by this type's own
  /// writes. A miss is read on demand. So an edit made in another process or
  /// on another device shows here after the next pass.
  @ObservationIgnored
  private var keychainPayloads: [UUID: ServerKeychainPayload?] = [:]

  /// Bumped by every keychain write made here, so a pass that started before
  /// one doesn't apply its older reads over it.
  @ObservationIgnored
  private var keychainGeneration = 0

  private func keychainPayload(for record: ConnectionRecord) -> ServerKeychainPayload? {
    if let cached = keychainPayloads[record.id] { return cached }
    let payload: ServerKeychainPayload?
    do {
      payload = try serverKeychain.value(url: record.url, username: record.user.username)?.payload
    } catch {
      Logger.api.notice("Could not read a server's keychain item: \(error)")
      payload = nil
    }
    keychainPayloads[record.id] = .some(payload)
    return payload
  }

  /// The headers a row's server sends: a pending edit, else headers not yet
  /// moved to the keychain, else the keychain's.
  private func effectiveHeaders(for record: ConnectionRecord) -> [Connection.HeaderValue]? {
    func values(_ headers: [ConnectionRecord.StoredHeader]) -> [Connection.HeaderValue] {
      headers.map { header in
        var value = Connection.HeaderValue(key: header.key, value: header.value)
        value.id = header.id
        return value
      }
    }
    if let pending = record.pendingExtraHeaders { return values(pending) }
    if !record.extraHeaders.isEmpty { return values(record.extraHeaders) }
    return keychainPayload(for: record)?.headerValues
  }

  /// `stored` as a row. ``Database/saveConnection(_:)`` leaves an existing
  /// row's header columns alone, and a new row's headers are in the keychain.
  private func record(for stored: StoredConnection) -> ConnectionRecord {
    var record = stored.toRecord(needsAuth: needsAuthIds.contains(stored.id))
    record.extraHeaders = []
    return record
  }

  /// Apply a fresh snapshot of records to the in-memory dict and the
  /// needs-auth set. Called by both the bootstrap read and the observer.
  /// Equality-guarded so `objectWillChange` only fires on real changes.
  ///
  /// Extra headers: see ``effectiveHeaders(for:)``.
  private func applyHydrate(records: [ConnectionRecord]) {
    var dict: [UUID: StoredConnection] = [:]
    var needsAuth: Set<UUID> = []
    for record in records {
      var stored = StoredConnection(record: record)
      stored.extraHeaders = effectiveHeaders(for: record) ?? []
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

  /// Store a sign-in and make its server active.
  ///
  /// Writes the credentials to the server's keychain item first, then the
  /// row. A row with the same normalised URL and username is updated rather
  /// than duplicated (keeping its local settings), since keychain sync may
  /// already have added it from another device. Clears any dismissal of the
  /// server on this device.
  ///
  /// Throws if either write fails. Unlike the other mutators this one can't
  /// just log and carry on: a login that doesn't survive to the next launch is
  /// worse than no login, and the user needs to be told rather than left
  /// looking at a button that did nothing.
  public func login(_ login: ValidatedLogin) throws {
    var connection = login.stored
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
    if !previewMode {
      try writeCredentials(login, for: connection)
    }
    needsAuthIds.remove(connection.id)
    try database.saveConnection(record(for: connection))
    try database.clearExtraHeaderColumns(forConnection: connection.id)
    try database.clearDismissal(url: connection.url, username: connection.user.username)
    // Eager, so the upcoming setActiveConnection → connectionChange →
    // refreshConnection sees the row immediately rather than a tick later
    // when the observer fires.
    connections[connection.id] = connection
    setActiveConnection(id: connection.id, animated: false)
  }

  public enum ReauthError: Error {
    /// The sign-in was for a different server or user.
    case identityMismatch
  }

  /// Stores a re-authentication of the server `id`. The caller has checked
  /// that `login` is for the same URL and user; it is checked again here,
  /// before anything is written.
  public func reauthenticate(_ id: UUID, with login: ValidatedLogin) throws {
    guard var stored = connections[id] else { return }
    guard ServerKeychain.key(for: login.stored) == ServerKeychain.key(for: stored) else {
      throw ReauthError.identityMismatch
    }
    stored.extraHeaders = login.stored.extraHeaders
    stored.authMethod = login.stored.authMethod ?? stored.authMethod
    try writeCredentials(login, for: stored)
    needsAuthIds.remove(id)
    try database.setNeedsAuth(false, forConnection: id)
    try database.saveConnection(record(for: stored))
    try database.clearExtraHeaderColumns(forConnection: id)
    connections[id] = stored
  }

  private func writeCredentials(_ login: ValidatedLogin, for stored: StoredConnection) throws {
    try serverKeychain.writeCredentials(
      url: stored.url, username: stored.user.username, token: login.token,
      headers: stored.extraHeaders, authMethod: stored.authMethod)
    keychainGeneration += 1
    keychainPayloads[stored.id] = .some(
      try serverKeychain.value(url: stored.url, username: stored.user.username)?.payload)
  }

  /// Edits the active server's extra headers.
  ///
  /// The edit is stored in the row as pending first, so it survives a failed
  /// keychain write and takes precedence until the keychain copy is verified;
  /// the next keychain pass writes it and clears it.
  public func setExtraHeaders(_ headers: [Connection.HeaderValue]) {
    guard let activeConnectionId, var stored = connections[activeConnectionId] else {
      Logger.api.warning("Tried to set extra headers but have no active connection (?)")
      return
    }
    Logger.api.trace("Updating extra headers in \(stored.id)")
    stored.extraHeaders = headers
    do {
      try database.setPendingExtraHeaders(
        headers.map { .init(id: $0.id, key: $0.key, value: $0.value) },
        forConnection: stored.id)
    } catch {
      Logger.api.error("setExtraHeaders DB write failed: \(error)")
    }
    // Eager, like every other mutator: the edit takes effect for this session
    // even if it didn't reach disk, rather than the UI silently reverting.
    connections[stored.id] = stored
    syncWithKeychain()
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
      try database.saveConnection(record(for: stored))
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
      try database.saveConnection(record(for: stored))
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
    do {
      try database.saveConnection(record(for: stored))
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
    do {
      try database.saveConnection(record(for: stored))
    } catch {
      Logger.api.error("setFriendlyName DB write failed: \(error)")
    }
    connections[stored.id] = stored
  }

  // MARK: - Removing

  /// Removes the active server from this device: its row and cached
  /// documents, recording it as dismissed so keychain sync doesn't add it
  /// back. Its iCloud Keychain item is left for the user's other devices.
  /// With sync off, the local item goes first; if that fails, nothing is
  /// removed and the error is thrown.
  public func removeFromThisDevice(animated: Bool) throws {
    Logger.api.info("Requested removal of the active server from this device")
    guard let activeConnectionId, let stored = connections[activeConnectionId] else {
      activeConnectionId = nil
      events.emit(.logout)
      return
    }
    let key = ServerKeychain.key(for: stored)
    let shared = connections.values.contains {
      $0.id != activeConnectionId && ServerKeychain.key(for: $0) == key
    }
    if serverKeychain.mode == .local, !shared, !previewMode {
      do {
        try serverKeychain.delete(key, synchronizable: false)
      } catch {
        throw ServerRemovalError.keychain(error)
      }
    }
    try database.deleteConnectionDismissing(id: activeConnectionId)
    removeFromMemory(id: activeConnectionId, animated: animated)
  }

  /// Deletes the server's login from iCloud Keychain. The user's other
  /// devices lose the saved login but keep the server and its documents, as
  /// does this one, which then needs to sign in again. Does not revoke the
  /// token on the server.
  public func removeSavedLoginFromICloud(id: UUID) throws {
    guard let stored = connections[id], serverKeychain.mode == .synced else { return }
    do {
      try serverKeychain.delete(ServerKeychain.key(for: stored), synchronizable: true)
    } catch {
      throw ServerRemovalError.keychain(error)
    }
    keychainGeneration += 1
    keychainPayloads[id] = .some(nil)
    markNeedsAuth(for: id)
    // Eager, so the banner shows without waiting for the observer.
    needsAuthIds.insert(id)
  }

  private func removeFromMemory(id: UUID, animated: Bool) {
    connections.removeValue(forKey: id)
    needsAuthIds.remove(id)
    keychainPayloads[id] = nil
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

  /// Whether servers sync through iCloud Keychain on this device.
  public private(set) var isKeychainSyncEnabled: Bool

  /// Servers whose login here differs from the one in iCloud Keychain, for
  /// the user to choose between.
  public private(set) var keychainConflicts: [KeychainConflict] = []

  @ObservationIgnored
  private var passTask: Task<Void, Never>?
  @ObservationIgnored
  private var passRequested = false

  /// Runs a keychain pass (``ServerKeychain/runPass(keychain:database:writes:discover:)``)
  /// off the main actor and applies what it found: the payload cache, servers
  /// synced from other devices, conflicts, and needs-auth for servers whose
  /// item is gone. A missing item never removes a server.
  ///
  /// One pass at a time; a call while one runs schedules one more after it.
  /// Skipped in preview mode. The app calls it at launch, on every return to
  /// the foreground and while onboarding shows, since iCloud Keychain posts
  /// no change notification.
  @discardableResult
  public func syncWithKeychain() -> Task<Void, Never> {
    guard !previewMode, reconcilesKeychain else { return Task {} }
    if let passTask {
      passRequested = true
      return passTask
    }
    let keychain = serverKeychain
    let database = database
    let generation = keychainGeneration
    let task = Task { [weak self] in
      let outcome = await Task.detached(priority: .utility) {
        ServerKeychain.runPass(keychain: keychain, database: database, writes: true, discover: true)
      }.value
      guard let self else { return }
      self.apply(outcome, generation: generation)
      self.passTask = nil
      if self.passRequested {
        self.passRequested = false
        await self.syncWithKeychain().value
      }
    }
    passTask = task
    return task
  }

  private func apply(_ outcome: KeychainPassOutcome, generation: Int) {
    keychainConflicts = outcome.conflicts
    isKeychainSyncEnabled = serverKeychain.mode == .synced
    guard generation == keychainGeneration else {
      // A write here raced the pass; its reads may predate it.
      passRequested = true
      return
    }
    keychainPayloads = outcome.payloads
    do {
      applyHydrate(records: try database.allConnections())
    } catch {
      Logger.api.error("Re-reading servers after the keychain pass failed: \(error)")
    }
    if outcome.transitionComplete {
      for id in outcome.missing where !needsAuthIds.contains(id) {
        Logger.api.notice(
          "Server \(id, privacy: .private(mask: .hash)) has no saved login; needs sign-in")
        markNeedsAuth(for: id)
        needsAuthIds.insert(id)
      }
    }
  }

  /// Turns iCloud Keychain sync on or off for this device.
  ///
  /// Off: every server's iCloud item is first copied to a local item and read
  /// back; only then does the setting change. Synced items are never updated
  /// or deleted, so the user's other devices keep working. Throws, leaving
  /// sync on, if a copy fails.
  ///
  /// On: the setting changes, and the pass publishes servers that only have a
  /// local item, uses the iCloud one where it exists, and reports a
  /// ``KeychainConflict`` where both exist and differ.
  public func setKeychainSyncEnabled(_ enabled: Bool) async throws {
    guard enabled != (serverKeychain.mode == .synced) else { return }
    await passTask?.value
    let keychain = serverKeychain
    let database = database
    if enabled {
      keychain.setMode(.synced)
    } else {
      let complete = await Task.detached(priority: .userInitiated) { () -> Bool in
        guard let records = try? database.allConnections() else { return false }
        return keychain.transition(to: .local, records: records).complete
      }.value
      guard complete else { throw KeychainSyncSwitchError.incomplete }
      keychain.setMode(.local)
    }
    keychainGeneration += 1
    isKeychainSyncEnabled = enabled
    await syncWithKeychain().value
  }

  /// Settles a conflict with the user's choice, then runs a pass.
  public func resolve(_ conflict: KeychainConflict, useICloud: Bool) async throws {
    let authMethod = connections.values.first {
      ServerKeychain.key(for: $0) == conflict.id
    }?.authMethod?.rawValue
    let keychain = serverKeychain
    try await Task.detached(priority: .userInitiated) {
      try keychain.resolve(conflict, useICloud: useICloud, authMethod: authMethod)
    }.value
    keychainGeneration += 1
    keychainConflicts.removeAll { $0 == conflict }
    await syncWithKeychain().value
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
