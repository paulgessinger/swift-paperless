//
//  ServerKeychain.swift
//  AppShared
//
//  One keychain item per server, keyed by URL + username, holding what a
//  second device needs to use the server: the token, the extra headers and
//  enough identity to build its connection row.
//

import Common
import DataModel
import Foundation
import Networking
import Persistence
import os

/// The value of a server's keychain item.
///
/// `version` is written as ``currentVersion``. A newer build may add fields;
/// this one decodes what it knows and drops the rest when it writes the item
/// back.
public struct ServerKeychainPayload: Codable, Equatable, Sendable {
  public static let currentVersion = 1

  public struct Header: Codable, Equatable, Sendable {
    public var id: UUID
    public var key: String
    public var value: String

    public init(id: UUID, key: String, value: String) {
      self.id = id
      self.key = key
      self.value = value
    }
  }

  public var version: Int
  public var url: URL
  public var username: String
  public var userID: UInt
  public var isSuperUser: Bool
  public var groups: [UInt]
  public var token: String?
  public var extraHeaders: [Header]
  public var friendlyName: String?
  /// Raw value of ``ConnectionAuthMethod``.
  public var authMethod: String?

  public init(
    url: URL, username: String, userID: UInt, isSuperUser: Bool, groups: [UInt] = [],
    token: String?, extraHeaders: [Header] = [], friendlyName: String? = nil,
    authMethod: String? = nil
  ) {
    version = Self.currentVersion
    self.url = url
    self.username = username
    self.userID = userID
    self.isSuperUser = isSuperUser
    self.groups = groups
    self.token = token
    self.extraHeaders = extraHeaders
    self.friendlyName = friendlyName
    self.authMethod = authMethod
  }

  enum CodingKeys: String, CodingKey {
    case version = "v"
    case url
    case username
    case userID = "user_id"
    case isSuperUser = "is_superuser"
    case groups
    case token
    case extraHeaders = "extra_headers"
    case friendlyName = "friendly_name"
    case authMethod = "auth_method"
  }

  public var key: KeychainItemKey {
    ServerKeychain.key(url: url, username: username)
  }

  public var headerValues: [Connection.HeaderValue] {
    extraHeaders.map { header in
      var value = Connection.HeaderValue(key: header.key, value: header.value)
      value.id = header.id
      return value
    }
  }

  static func headers(_ values: [Connection.HeaderValue]) -> [Header] {
    values.map { Header(id: $0.id, key: $0.key, value: $0.value) }
  }

  /// `stored`'s fields, with `token`.
  public init(stored: StoredConnection, token: String?) {
    self.init(
      url: stored.url, username: stored.user.username, userID: stored.user.id,
      isSuperUser: stored.user.isSuperUser, groups: stored.user.groups, token: token,
      extraHeaders: Self.headers(stored.extraHeaders), friendlyName: stored.friendlyName,
      authMethod: stored.authMethod?.rawValue)
  }

  /// `record`'s fields, with `token`.
  init(record: ConnectionRecord, token: String?) {
    self.init(
      url: record.url, username: record.user.username, userID: record.user.id,
      isSuperUser: record.user.isSuperUser, groups: record.user.groups, token: token,
      extraHeaders: record.extraHeaders.map { Header(id: $0.id, key: $0.key, value: $0.value) },
      friendlyName: record.friendlyName, authMethod: record.authMethod)
  }

  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }()

  func encoded() throws(Keychain.KeychainError) -> Data {
    do {
      return try Self.encoder.encode(self)
    } catch {
      throw .invalidItemFormat
    }
  }
}

/// What a server's keychain item holds.
enum ServerKeychainValue: Equatable {
  case payload(ServerKeychainPayload)
  /// The raw token items written before the payload existed. Empty means none.
  case legacyToken(String?)

  init(data: Data) {
    if let payload = try? JSONDecoder().decode(ServerKeychainPayload.self, from: data) {
      self = .payload(payload)
    } else {
      let token = String(data: data, encoding: .utf8)
      self = .legacyToken(token?.isEmpty == false ? token : nil)
    }
  }

  /// The token, with an empty string read as none.
  var token: String? {
    let token =
      switch self {
      case .payload(let payload): payload.token
      case .legacyToken(let token): token
      }
    return token?.isEmpty == false ? token : nil
  }

  var payload: ServerKeychainPayload? {
    if case .payload(let payload) = self { payload } else { nil }
  }
}

/// Reads and writes servers' keychain items.
///
/// With sync on, an item is written synchronizable, so iCloud Keychain carries
/// it (end to end encrypted) to the user's other devices and into backups.
/// With sync off it is written local only, and the synchronizable copy is left
/// alone: deleting it would delete it on every device.
///
/// A key can hold both variants. Reads take the synchronizable one first when
/// sync is on, the local one first when it is off.
///
/// Thread-safe: it holds no state besides the store, and each keychain call is
/// atomic. The reconcile pass is the only multi-step writer and runs on the
/// main actor (``ConnectionManager``); a concurrent reader sees the old or the
/// new item, both of which hold a working token.
public final class ServerKeychain: Sendable {
  /// The real keychain, with sync following the user's setting.
  public static let shared = ServerKeychain(
    store: SystemKeychainStore(),
    isSyncEnabled: { SettingsStore.shared[.syncServersWithICloudKeychain] })

  let store: any KeychainStore
  private let isSyncEnabledProvider: @Sendable () -> Bool

  public init(store: any KeychainStore, isSyncEnabled: @escaping @Sendable () -> Bool) {
    self.store = store
    isSyncEnabledProvider = isSyncEnabled
  }

  public var isSyncEnabled: Bool { isSyncEnabledProvider() }

  public static func key(url: URL, username: String) -> KeychainItemKey {
    KeychainItemKey(service: url.absoluteString, account: username)
  }

  public static func key(for stored: StoredConnection) -> KeychainItemKey {
    key(url: stored.url, username: stored.user.username)
  }

  static func key(for record: ConnectionRecord) -> KeychainItemKey {
    key(url: record.url, username: record.user.username)
  }

  /// The preferred item under `key`, or `nil` if there is none.
  func value(for key: KeychainItemKey) throws(Keychain.KeychainError) -> ServerKeychainValue? {
    let items = try store.items(for: key)
    let preferSynced = isSyncEnabled
    let item =
      items.first { $0.synchronizable == preferSynced } ?? items.first
    return item?.data.map(ServerKeychainValue.init(data:))
  }

  public func payload(for key: KeychainItemKey) throws(Keychain.KeychainError)
    -> ServerKeychainPayload?
  {
    try value(for: key)?.payload
  }

  public func token(for key: KeychainItemKey) throws(Keychain.KeychainError) -> String? {
    try value(for: key)?.token
  }

  /// Writes `payload` where the setting says. With sync on, a local copy is
  /// then removed, so it can't go stale behind the synced one.
  public func save(_ payload: ServerKeychainPayload) throws(Keychain.KeychainError) {
    try save(payload, synchronizable: isSyncEnabled)
  }

  func save(_ payload: ServerKeychainPayload, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    try store.set(payload.encoded(), for: payload.key, synchronizable: synchronizable)
    if synchronizable {
      deleteLocalCopy(payload.key)
    }
  }

  private func deleteLocalCopy(_ key: KeychainItemKey) {
    do {
      try store.delete(key, synchronizable: false)
    } catch {
      Logger.api.error("Could not delete the local copy of a synced server item: \(error)")
    }
  }

  /// Applies `change` to the item under `key`, or to `initial` if the key has
  /// no payload yet (a legacy item's token is carried over).
  public func update(
    _ key: KeychainItemKey, initial: () -> ServerKeychainPayload,
    _ change: (inout ServerKeychainPayload) -> Void
  ) throws(Keychain.KeychainError) {
    let existing = try value(for: key)
    var payload: ServerKeychainPayload
    switch existing {
    case .payload(let stored): payload = stored
    case .legacyToken(let token):
      payload = initial()
      payload.token = token
    case nil: payload = initial()
    }
    let before = payload
    change(&payload)
    guard payload != before || existing?.payload == nil else { return }
    try save(payload)
  }

  /// Deletes the server's item. The synchronizable one only with sync on,
  /// which removes it from the user's other devices too.
  public func remove(_ key: KeychainItemKey) throws(Keychain.KeychainError) {
    try store.delete(key, synchronizable: false)
    if isSyncEnabled {
      try store.delete(key, synchronizable: true)
    }
  }
}
