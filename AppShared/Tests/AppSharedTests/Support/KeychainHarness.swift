import Common
import DataModel
import Foundation
import Networking
import Persistence
import os

@testable import AppShared

/// A ``ServerKeychain`` over an in-memory store, with the sync setting held
/// in a flag the test flips.
final class KeychainHarness: Sendable {
  let store = InMemoryKeychainStore()
  private let syncEnabled: OSAllocatedUnfairLock<Bool>
  let keychain: ServerKeychain
  /// A suite of its own, so the migration flag starts unset.
  nonisolated(unsafe) let defaults: UserDefaults

  init(syncEnabled: Bool = true) {
    let flag = OSAllocatedUnfairLock(initialState: syncEnabled)
    self.syncEnabled = flag
    keychain = ServerKeychain(store: store, isSyncEnabled: { flag.withLock { $0 } })
    defaults = UserDefaults(suiteName: "KeychainHarness-\(UUID().uuidString)")!
  }

  var isSyncEnabled: Bool {
    get { syncEnabled.withLock { $0 } }
    set { syncEnabled.withLock { $0 = newValue } }
  }

  static let url = URL(string: "https://paperless.example.com/api/")!

  static func record(
    id: UUID = UUID(), url: URL = url, username: String = "alice",
    headers: [ConnectionRecord.StoredHeader] = []
  ) -> ConnectionRecord {
    ConnectionRecord(
      id: id, url: url, friendlyName: "Home",
      user: .init(id: 7, isSuperUser: false, username: username, groups: [2]),
      extraHeaders: headers, authMethod: "token")
  }

  static func payload(
    url: URL = url, username: String = "bob", token: String? = "synced-token",
    headers: [ServerKeychainPayload.Header] = []
  ) -> ServerKeychainPayload {
    ServerKeychainPayload(
      url: url, username: username, userID: 3, isSuperUser: true, groups: [1], token: token,
      extraHeaders: headers, friendlyName: "Office", authMethod: "password")
  }

  func key(_ record: ConnectionRecord) -> KeychainItemKey {
    ServerKeychain.key(url: record.url, username: record.user.username)
  }

  /// The value stored under `key` with the given flag, decoded.
  func value(_ key: KeychainItemKey, synchronizable: Bool) -> ServerKeychainValue? {
    store.data(for: key, synchronizable: synchronizable).map(ServerKeychainValue.init(data:))
  }

  func put(_ payload: ServerKeychainPayload, synchronizable: Bool) throws {
    try store.set(JSONEncoder().encode(payload), for: payload.key, synchronizable: synchronizable)
  }

  func putLegacyToken(_ token: String, for key: KeychainItemKey) throws {
    try store.set(Data(token.utf8), for: key, synchronizable: false)
  }
}
