//
//  ServerKeychain.swift
//  AppShared
//
//  One keychain item per server, filed under its normalised URL (service)
//  and username (account), holding what is needed to connect: the token, the
//  extra headers and the sign-in method.
//

import Common
import DataModel
import Foundation
import Networking
import Persistence
import os

/// The value of a server's keychain item.
///
/// Only what connecting needs. The display name and the user's details stay
/// in the device's database. Version 1 payloads, which also carried those,
/// decode: unknown keys are ignored.
public struct ServerKeychainPayload: Codable, Equatable, Sendable {
  public static let currentVersion = 2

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
  public var token: String?
  public var extraHeaders: [Header]
  /// Raw value of ``ConnectionAuthMethod``.
  public var authMethod: String?

  public init(token: String?, extraHeaders: [Header] = [], authMethod: String? = nil) {
    version = Self.currentVersion
    self.token = token
    self.extraHeaders = extraHeaders
    self.authMethod = authMethod
  }

  enum CodingKeys: String, CodingKey {
    case version = "v"
    case token
    case extraHeaders = "extra_headers"
    case authMethod = "auth_method"
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    version = try container.decode(Int.self, forKey: .version)
    token = try container.decodeIfPresent(String.self, forKey: .token)
    extraHeaders = try container.decodeIfPresent([Header].self, forKey: .extraHeaders) ?? []
    authMethod = try container.decodeIfPresent(String.self, forKey: .authMethod)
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

  static func headers(_ stored: [ConnectionRecord.StoredHeader]) -> [Header] {
    stored.map { Header(id: $0.id, key: $0.key, value: $0.value) }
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
enum ServerKeychainValue: Equatable, Sendable {
  case payload(ServerKeychainPayload)
  /// The raw token items written before the payload existed.
  case legacyToken(String?)

  init(data: Data) {
    if let payload = try? JSONDecoder().decode(ServerKeychainPayload.self, from: data) {
      self = .payload(payload)
    } else {
      self = .legacyToken(String(data: data, encoding: .utf8))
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

  /// A payload for this value: itself, or a legacy token with `authMethod`.
  func upgraded(authMethod: String?) -> ServerKeychainPayload {
    payload ?? ServerKeychainPayload(token: token, authMethod: authMethod)
  }

  /// Whether a user would see these as different logins.
  func differs(from other: ServerKeychainValue) -> Bool {
    guard let mine = payload, let theirs = other.payload else {
      return token != other.token
    }
    return mine.token != theirs.token || mine.extraHeaders != theirs.extraHeaders
      || mine.authMethod != theirs.authMethod
  }
}

/// Which class of keychain item holds the servers.
public enum ServerKeychainMode: String, Sendable {
  /// Synchronizable: iCloud Keychain carries the items to the user's other
  /// devices and into backups, end to end encrypted.
  case synced
  /// This device only.
  case local

  var synchronizable: Bool { self == .synced }
}

/// Reads and writes servers' keychain items, in one class at a time.
///
/// The mode is the "Sync servers with iCloud Keychain" setting. Every lookup,
/// listing, write and delete is scoped to that mode's class. The one exception
/// is a read-only fallback while the switch to the mode is unfinished
/// (``isTransitionComplete``): a server not yet in the mode's class is read
/// from the local class, under its normalised key and then under the exact
/// URL string earlier builds used.
///
/// Thread-safe: it holds no state besides the store and the settings, and each
/// keychain call is atomic.
public final class ServerKeychain: Sendable {
  /// The real keychain and the app group's settings, which the Share
  /// Extension reads too.
  public static let shared = ServerKeychain(store: SystemKeychainStore(), settings: .shared)

  let store: any KeychainStore
  let settings: SettingsStore

  public init(store: any KeychainStore, settings: SettingsStore) {
    self.store = store
    self.settings = settings
  }

  public var mode: ServerKeychainMode {
    settings[.syncServersWithICloudKeychain] ? .synced : .local
  }

  /// The mode whose switch last finished; `nil` before the first.
  var appliedMode: ServerKeychainMode? {
    settings[.serverKeychainAppliedMode].flatMap(ServerKeychainMode.init(rawValue:))
  }

  func setAppliedMode(_ mode: ServerKeychainMode) {
    settings[.serverKeychainAppliedMode] = mode.rawValue
  }

  func setMode(_ mode: ServerKeychainMode) {
    settings[.syncServersWithICloudKeychain] = mode == .synced
  }

  public var isTransitionComplete: Bool { appliedMode == mode }

  // MARK: Keys

  /// The key a server's item is filed under.
  public static func key(url: URL, username: String) -> KeychainItemKey {
    KeychainItemKey(service: ServerAddress.normalized(url), account: username)
  }

  /// The key earlier builds filed a token under: the URL exactly as stored.
  static func legacyKey(url: URL, username: String) -> KeychainItemKey {
    KeychainItemKey(service: url.absoluteString, account: username)
  }

  public static func key(for stored: StoredConnection) -> KeychainItemKey {
    key(url: stored.url, username: stored.user.username)
  }

  static func key(for record: ConnectionRecord) -> KeychainItemKey {
    key(url: record.url, username: record.user.username)
  }

  // MARK: Reading

  func read(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError)
    -> ServerKeychainValue?
  {
    try store.read(key, synchronizable: synchronizable).map(ServerKeychainValue.init(data:))
  }

  /// The local item an earlier build or the local mode left: under the
  /// normalised key, else the exact URL string.
  func readLocal(url: URL, username: String) throws(Keychain.KeychainError)
    -> ServerKeychainValue?
  {
    let key = Self.key(url: url, username: username)
    if let value = try read(key, synchronizable: false) { return value }
    let legacy = Self.legacyKey(url: url, username: username)
    guard legacy != key else { return nil }
    return try read(legacy, synchronizable: false)
  }

  /// The server's item in the active class, falling back to the local class
  /// while the switch to the mode is unfinished. `nil` means not found.
  func value(url: URL, username: String) throws(Keychain.KeychainError) -> ServerKeychainValue? {
    let mode = mode
    let key = Self.key(url: url, username: username)
    if mode == .synced {
      if let value = try read(key, synchronizable: true) { return value }
      guard !isTransitionComplete else { return nil }
    }
    return try readLocal(url: url, username: username)
  }

  public func token(url: URL, username: String) throws(Keychain.KeychainError) -> String? {
    try value(url: url, username: username)?.token
  }

  // MARK: Writing

  /// Writes a sign-in's credentials over the server's item in the active
  /// class, creating it if there is none.
  public func writeCredentials(
    url: URL, username: String, token: String?, headers: [Connection.HeaderValue],
    authMethod: ConnectionAuthMethod?
  ) throws(Keychain.KeychainError) {
    let payload = ServerKeychainPayload(
      token: token, extraHeaders: ServerKeychainPayload.headers(headers),
      authMethod: authMethod?.rawValue)
    try writeVerified(
      payload, key: Self.key(url: url, username: username), synchronizable: mode.synchronizable)
  }

  /// Replaces the headers of the server's item in the active class, keeping
  /// the rest of a fresh read. An item that isn't there isn't created: that
  /// would publish a payload without a token.
  func writeHeaders(_ headers: [ServerKeychainPayload.Header], key: KeychainItemKey)
    throws(Keychain.KeychainError) -> ServerKeychainPayload
  {
    let synchronizable = mode.synchronizable
    guard let current = try read(key, synchronizable: synchronizable) else {
      throw .itemNotFound
    }
    var payload = current.upgraded(authMethod: nil)
    payload.extraHeaders = headers
    try writeVerified(payload, key: key, synchronizable: synchronizable)
    return payload
  }

  /// Writes `payload` and reads it back; throws unless the read matches.
  func writeVerified(_ payload: ServerKeychainPayload, key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    try store.set(payload.encoded(), for: key, synchronizable: synchronizable)
    guard try read(key, synchronizable: synchronizable)?.payload == payload else {
      throw .invalidItemFormat
    }
  }

  /// Deletes the server's item in the given class. Not found is not an error.
  func delete(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError) {
    do {
      try store.delete(key, synchronizable: synchronizable)
    } catch .itemNotFound {
    }
  }
}
