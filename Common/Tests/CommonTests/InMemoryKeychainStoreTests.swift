import Foundation
import Testing

@testable import Common

@Suite
struct InMemoryKeychainStoreTests {
  private let key = KeychainItemKey(service: "https://example.com/api/", account: "alice")

  @Test("a synced and a local item live side by side under one key")
  func syncFlagIsPartOfIdentity() throws {
    let store = InMemoryKeychainStore()
    try store.add(Data("synced".utf8), for: key, synchronizable: true)
    try store.add(Data("local".utf8), for: key, synchronizable: false)

    #expect(try store.read(key, synchronizable: true) == Data("synced".utf8))
    #expect(try store.read(key, synchronizable: false) == Data("local".utf8))
    #expect(try store.keys(synchronizable: true) == [key])
  }

  @Test("adding twice is a duplicate; updating or deleting nothing is not found")
  func addUpdateDeleteSemantics() throws {
    let store = InMemoryKeychainStore()
    #expect(throws: Keychain.KeychainError.itemNotFound) {
      try store.update(Data(), for: key, synchronizable: false)
    }
    try store.add(Data("a".utf8), for: key, synchronizable: false)
    #expect(throws: Keychain.KeychainError.duplicateItem) {
      try store.add(Data("b".utf8), for: key, synchronizable: false)
    }
    try store.update(Data("c".utf8), for: key, synchronizable: false)
    #expect(try store.read(key, synchronizable: false) == Data("c".utf8))
    try store.delete(key, synchronizable: false)
    #expect(throws: Keychain.KeychainError.itemNotFound) {
      try store.delete(key, synchronizable: false)
    }
  }

  @Test("deleting the local item leaves the synced one")
  func deleteNamesOneClass() throws {
    let store = InMemoryKeychainStore()
    try store.set(Data("synced".utf8), for: key, synchronizable: true)
    try store.set(Data("local".utf8), for: key, synchronizable: false)

    try store.delete(key, synchronizable: false)

    #expect(try store.read(key, synchronizable: false) == nil)
    #expect(try store.read(key, synchronizable: true) != nil)
  }

  @Test("a vanishing item is listed but not read")
  func vanishingItem() throws {
    let store = InMemoryKeychainStore()
    try store.add(Data("x".utf8), for: key, synchronizable: true)
    store.vanishOnRead(key, synchronizable: true)
    #expect(try store.keys(synchronizable: true) == [key])
    #expect(try store.read(key, synchronizable: true) == nil)
  }

  @Test("an injected failure throws from every call")
  func failureThrows() throws {
    let store = InMemoryKeychainStore()
    store.setFailure(.unexpectedStatus(-25308))
    #expect(throws: Keychain.KeychainError.self) { try store.keys(synchronizable: true) }
    store.setFailure(nil)
    #expect(try store.keys(synchronizable: true).isEmpty)
  }
}

@Suite
struct ServerAddressTests {
  @Test(
    "equivalent URLs normalise alike",
    arguments: [
      ("HTTPS://Paperless.Example.com:443/api", "https://paperless.example.com/api/"),
      ("https://paperless.example.com/api/", "https://paperless.example.com/api/"),
      ("http://host:80", "http://host/"),
      ("http://host:8000/", "http://host:8000/"),
      ("https://user@host/api", "https://host/api/"),
    ])
  func normalises(input: String, expected: String) {
    #expect(ServerAddress.normalized(URL(string: input)!) == expected)
  }
}
