import Foundation
import Testing

@testable import Common

@Suite
struct InMemoryKeychainStoreTests {
  private let key = KeychainItemKey(service: "https://example.com/api/", account: "alice")

  @Test("a synced and a local item live side by side under one key")
  func syncFlagIsPartOfIdentity() throws {
    let store = InMemoryKeychainStore()
    try store.set(Data("synced".utf8), for: key, synchronizable: true)
    try store.set(Data("local".utf8), for: key, synchronizable: false)

    let items = try store.items(for: key)
    #expect(items.count == 2)
    #expect(items.first { $0.synchronizable }?.data == Data("synced".utf8))
    #expect(items.first { !$0.synchronizable }?.data == Data("local".utf8))
  }

  @Test("deleting the local item leaves the synced one")
  func deleteNamesOneVariant() throws {
    let store = InMemoryKeychainStore()
    try store.set(Data("synced".utf8), for: key, synchronizable: true)
    try store.set(Data("local".utf8), for: key, synchronizable: false)

    try store.delete(key, synchronizable: false)
    try store.delete(key, synchronizable: false)

    #expect(try store.items(for: key).map(\.synchronizable) == [true])
  }

  @Test("listing returns keys and flags without data")
  func allItemsHasNoData() throws {
    let store = InMemoryKeychainStore()
    try store.set(Data("x".utf8), for: key, synchronizable: true)

    let all = try store.allItems()
    #expect(all == [KeychainItem(key: key, synchronizable: true)])
  }

  @Test("an injected failure throws from every call")
  func failureThrows() throws {
    let store = InMemoryKeychainStore()
    store.setFailure(.unexpectedStatus(-25308))
    #expect(throws: Keychain.KeychainError.self) { try store.allItems() }
    store.setFailure(nil)
    #expect(try store.allItems().isEmpty)
  }
}
