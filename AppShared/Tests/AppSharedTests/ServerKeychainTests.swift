import Common
import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@Suite
struct ServerKeychainTests {
  // MARK: Reading and writing

  @Test("a raw token item from an earlier build reads as its token")
  func legacyTokenIsRead() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    try harness.putLegacyToken("old-token", for: harness.key(record))

    #expect(try harness.keychain.token(for: harness.key(record)) == "old-token")
    #expect(try harness.keychain.payload(for: harness.key(record)) == nil)
  }

  @Test("an empty token reads as none")
  func emptyTokenIsNil() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    try harness.putLegacyToken("", for: harness.key(record))
    #expect(try harness.keychain.token(for: harness.key(record)) == nil)
  }

  @Test("with sync on, setting a token writes a synced payload and drops the local copy")
  func setTokenWritesSynced() throws {
    let harness = KeychainHarness(syncEnabled: true)
    let stored = StoredConnection(
      url: KeychainHarness.url,
      extraHeaders: [Connection.HeaderValue(key: "X-Auth", value: "secret")],
      user: User(id: 7, isSuperUser: false, username: "alice"), friendlyName: "Home",
      authMethod: .password)
    try harness.putLegacyToken("old", for: ServerKeychain.key(for: stored))

    try stored.setToken("new", in: harness.keychain)

    let key = ServerKeychain.key(for: stored)
    let payload = try #require(harness.value(key, synchronizable: true)?.payload)
    #expect(payload.token == "new")
    #expect(payload.extraHeaders.map(\.value) == ["secret"])
    #expect(payload.friendlyName == "Home")
    #expect(payload.authMethod == "password")
    #expect(payload.userID == 7)
    #expect(harness.store.data(for: key, synchronizable: false) == nil)
    #expect(try stored.token(in: harness.keychain) == "new")
  }

  @Test("with sync off, a token is written locally and the synced copy is left alone")
  func setTokenWithSyncOffStaysLocal() throws {
    let harness = KeychainHarness(syncEnabled: false)
    let synced = KeychainHarness.payload(username: "alice", token: "other-device")
    try harness.put(synced, synchronizable: true)
    let stored = StoredConnection(
      url: KeychainHarness.url, extraHeaders: [],
      user: User(id: 7, isSuperUser: false, username: "alice"))

    try stored.setToken("this-device", in: harness.keychain)

    #expect(harness.value(synced.key, synchronizable: true)?.token == "other-device")
    #expect(harness.value(synced.key, synchronizable: false)?.token == "this-device")
    #expect(try stored.token(in: harness.keychain) == "this-device")
  }

  @Test("removing with sync off leaves the synced item for the other devices")
  func removeWithSyncOffKeepsSynced() throws {
    let harness = KeychainHarness(syncEnabled: false)
    let payload = KeychainHarness.payload()
    try harness.put(payload, synchronizable: true)
    try harness.put(payload, synchronizable: false)

    try harness.keychain.remove(payload.key)

    #expect(harness.value(payload.key, synchronizable: false) == nil)
    #expect(harness.value(payload.key, synchronizable: true) != nil)

    harness.isSyncEnabled = true
    try harness.keychain.remove(payload.key)
    #expect(harness.value(payload.key, synchronizable: true) == nil)
  }

  @Test("an update keeps a legacy item's token")
  func updateCarriesLegacyToken() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    let key = harness.key(record)
    try harness.putLegacyToken("legacy", for: key)

    try harness.keychain.update(
      key, initial: { ServerKeychainPayload(record: record, token: nil) }
    ) { $0.friendlyName = "Renamed" }

    let payload = try #require(harness.value(key, synchronizable: true)?.payload)
    #expect(payload.token == "legacy")
    #expect(payload.friendlyName == "Renamed")
  }

  // MARK: Reconcile

  @Test("a legacy local token becomes a synced payload built from the row")
  func reconcileMigratesLegacyToken() throws {
    let harness = KeychainHarness(syncEnabled: true)
    let record = KeychainHarness.record(headers: [.init(key: "X-Org", value: "acme")])
    try harness.putLegacyToken("legacy", for: harness.key(record))

    let result = try harness.keychain.reconcile(records: [record], pruneMissing: false)

    let payload = try #require(result.payloads[record.id])
    #expect(payload.token == "legacy")
    #expect(payload.extraHeaders.map(\.key) == ["X-Org"])
    #expect(payload.friendlyName == "Home")
    #expect(payload.userID == 7)
    #expect(payload.groups == [2])
    #expect(harness.value(harness.key(record), synchronizable: true)?.payload == payload)
    #expect(harness.store.data(for: harness.key(record), synchronizable: false) == nil)
    #expect(result.isComplete(for: [record]))
  }

  @Test("when both exist, the synced item wins and the local one is deleted")
  func reconcileSyncedWins() throws {
    let harness = KeychainHarness(syncEnabled: true)
    let record = KeychainHarness.record()
    let synced = KeychainHarness.payload(username: "alice", token: "synced")
    try harness.put(synced, synchronizable: true)
    try harness.putLegacyToken("local", for: harness.key(record))

    let result = try harness.keychain.reconcile(records: [record], pruneMissing: false)

    #expect(result.payloads[record.id] == synced)
    #expect(harness.store.data(for: harness.key(record), synchronizable: false) == nil)
  }

  @Test("a server with no token gets a payload, so it can sync too")
  func reconcileCreatesPayloadWithoutToken() throws {
    let harness = KeychainHarness(syncEnabled: true)
    let record = KeychainHarness.record()

    let result = try harness.keychain.reconcile(records: [record], pruneMissing: false)

    let payload = try #require(result.payloads[record.id])
    #expect(payload.token == nil)
    #expect(harness.value(harness.key(record), synchronizable: true)?.payload == payload)
  }

  @Test("with sync off, a synced-only server gets a local copy and the synced one stays")
  func reconcileSyncOffCopiesLocally() throws {
    let harness = KeychainHarness(syncEnabled: false)
    let record = KeychainHarness.record()
    let synced = KeychainHarness.payload(username: "alice")
    try harness.put(synced, synchronizable: true)

    let result = try harness.keychain.reconcile(records: [record], pruneMissing: true)

    #expect(result.payloads[record.id] == synced)
    #expect(harness.value(synced.key, synchronizable: false)?.payload == synced)
    #expect(harness.value(synced.key, synchronizable: true)?.payload == synced)
    #expect(result.discovered.isEmpty)
  }

  @Test("with sync off, a legacy token is converted but stays local")
  func reconcileSyncOffKeepsLocal() throws {
    let harness = KeychainHarness(syncEnabled: false)
    let record = KeychainHarness.record()
    try harness.putLegacyToken("legacy", for: harness.key(record))

    let result = try harness.keychain.reconcile(records: [record], pruneMissing: false)

    #expect(result.payloads[record.id]?.token == "legacy")
    #expect(harness.value(harness.key(record), synchronizable: false)?.payload?.token == "legacy")
    #expect(harness.store.data(for: harness.key(record), synchronizable: true) == nil)
  }

  @Test("a second pass changes nothing")
  func reconcileIsIdempotent() throws {
    let harness = KeychainHarness(syncEnabled: true)
    let record = KeychainHarness.record()
    try harness.putLegacyToken("legacy", for: harness.key(record))

    let first = try harness.keychain.reconcile(records: [record], pruneMissing: false)
    let stored = harness.store.data(for: harness.key(record), synchronizable: true)
    let second = try harness.keychain.reconcile(records: [record], pruneMissing: true)

    #expect(first == second)
    #expect(harness.store.data(for: harness.key(record), synchronizable: true) == stored)
  }

  @Test("an unreadable keychain throws and writes nothing")
  func reconcileFailsWhenLocked() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    harness.store.setFailure(.unexpectedStatus(-25308))

    #expect(throws: Keychain.KeychainError.self) {
      try harness.keychain.reconcile(records: [record], pruneMissing: true)
    }
    harness.store.setFailure(nil)
    #expect(try harness.store.allItems().isEmpty)
  }
}

@MainActor
@Suite
struct ConnectionManagerKeychainTests {
  @Test("the launch pass migrates every server and records it")
  func launchMigrates() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    let database = try Database.inMemory()
    try database.upsertConnection(record)
    try harness.putLegacyToken("legacy", for: harness.key(record))

    let manager = ConnectionManager(
      database: database, previewMode: false, serverKeychain: harness.keychain,
      reconcilesKeychain: true, keychainDefaults: harness.defaults)

    #expect(manager.isKeychainMigrated)
    #expect(harness.value(harness.key(record), synchronizable: true)?.token == "legacy")
    #expect(try manager.connections[record.id]?.token(in: harness.keychain) == "legacy")
  }

  @Test("a locked keychain leaves the migration for the next pass")
  func lockedKeychainRetries() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    let database = try Database.inMemory()
    try database.upsertConnection(record)
    harness.store.setFailure(.unexpectedStatus(-25308))

    let manager = ConnectionManager(
      database: database, previewMode: false, serverKeychain: harness.keychain,
      reconcilesKeychain: true, keychainDefaults: harness.defaults)
    #expect(!manager.isKeychainMigrated)

    harness.store.setFailure(nil)
    manager.syncWithKeychain()
    #expect(manager.isKeychainMigrated)
  }
}
