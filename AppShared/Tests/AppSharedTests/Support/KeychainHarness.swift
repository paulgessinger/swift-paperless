import Common
import DataModel
import Foundation
import Networking
import Persistence

@testable import AppShared

/// A ``ServerKeychain`` over an in-memory store and settings of its own.
@MainActor
final class KeychainHarness {
  let store = InMemoryKeychainStore()
  let settings: SettingsStore
  let keychain: ServerKeychain
  let database: Database

  static let url = URL(string: "https://paperless.example.com/api/")!

  init(syncEnabled: Bool = true) throws {
    let defaults = UserDefaults(suiteName: "KeychainHarness-\(UUID().uuidString)")!
    settings = SettingsStore(suites: [.device: defaults, .shared: defaults])
    settings[.syncServersWithICloudKeychain] = syncEnabled
    keychain = ServerKeychain(store: store, settings: settings)
    database = try Database.inMemory()
  }

  /// Records the switch to the current mode as finished, as after a first
  /// launch of this build.
  func markApplied() {
    keychain.setAppliedMode(keychain.mode)
  }

  func makeManager() -> ConnectionManager {
    ConnectionManager(
      database: database, previewMode: false, serverKeychain: keychain, reconcilesKeychain: true)
  }

  /// A manager whose launch pass has finished.
  func makeSettledManager() async -> ConnectionManager {
    let manager = makeManager()
    await manager.syncWithKeychain().value
    return manager
  }

  @discardableResult
  func insert(
    id: UUID = UUID(), url: URL = url, username: String = "alice",
    headers: [ConnectionRecord.StoredHeader] = [], authMethod: String? = "token"
  ) throws -> ConnectionRecord {
    let record = ConnectionRecord(
      id: id, url: url, friendlyName: "Home",
      user: .init(id: 7, isSuperUser: false, username: username, groups: [2]),
      extraHeaders: headers, authMethod: authMethod)
    try database.upsertConnection(record)
    return record
  }

  func key(url: URL = url, username: String = "alice") -> KeychainItemKey {
    ServerKeychain.key(url: url, username: username)
  }

  func value(_ key: KeychainItemKey, synchronizable: Bool) -> ServerKeychainValue? {
    store.data(for: key, synchronizable: synchronizable).map(ServerKeychainValue.init(data:))
  }

  func put(
    token: String?, headers: [ServerKeychainPayload.Header] = [], authMethod: String? = "token",
    key: KeychainItemKey, synchronizable: Bool
  ) throws {
    let payload = ServerKeychainPayload(
      token: token, extraHeaders: headers, authMethod: authMethod)
    try store.set(JSONEncoder().encode(payload), for: key, synchronizable: synchronizable)
  }

  func putLegacyToken(_ token: String, key: KeychainItemKey) throws {
    try store.set(Data(token.utf8), for: key, synchronizable: false)
  }

  static func login(
    url: URL = url, username: String = "alice", token: String? = "fresh",
    headers: [Connection.HeaderValue] = [], authMethod: ConnectionAuthMethod = .token
  ) -> ValidatedLogin {
    ValidatedLogin(
      stored: StoredConnection(
        url: url, extraHeaders: headers,
        user: User(id: 3, isSuperUser: false, username: username), authMethod: authMethod),
      token: token)
  }
}
