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

  private func makeManager(
    _ harness: KeychainHarness, records: [ConnectionRecord] = [], migrated: Bool = true
  ) throws -> (ConnectionManager, Database) {
    let database = try Database.inMemory()
    for record in records { try database.upsertConnection(record) }
    if migrated {
      harness.defaults.set(
        ConnectionManager.keychainMigrationVersion,
        forKey: ConnectionManager.keychainMigrationKey)
    }
    let manager = ConnectionManager(
      database: database, previewMode: false, serverKeychain: harness.keychain,
      reconcilesKeychain: true, keychainDefaults: harness.defaults)
    return (manager, database)
  }

  @Test("a server synced from another device is added with default local settings")
  func discoveryAddsServer() throws {
    let harness = KeychainHarness()
    let synced = KeychainHarness.payload(headers: [.init(id: UUID(), key: "X-A", value: "b")])
    try harness.put(synced, synchronizable: true)

    let (manager, database) = try makeManager(harness)

    let records = try database.allConnections()
    let record = try #require(records.first)
    #expect(records.count == 1)
    #expect(record.url == synced.url)
    #expect(record.user.username == "bob")
    #expect(record.user.id == 3)
    #expect(record.friendlyName == "Office")
    #expect(record.authMethod == "password")
    #expect(record.identity == nil)
    #expect(record.offlineBrowsingMode == "recentlyBrowsed")
    #expect(!record.syncOverCellular)
    #expect(!record.needsAuth)
    #expect(manager.activeConnectionId == record.id)
    #expect(try manager.connections[record.id]?.token(in: harness.keychain) == "synced-token")
  }

  @Test("polling again, or with the server already local, adds nothing")
  func discoveryIsIdempotent() throws {
    let harness = KeychainHarness()
    let local = KeychainHarness.record(username: "bob")
    try harness.put(KeychainHarness.payload(username: "bob"), synchronizable: true)

    let (manager, database) = try makeManager(harness, records: [local])
    manager.syncWithKeychain()
    manager.syncWithKeychain()

    #expect(try database.allConnections().map(\.id) == [local.id])
  }

  @Test("a server whose synced item was deleted elsewhere is removed")
  func removalPropagates() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    let other = KeychainHarness.record(username: "carol")
    // The launch pass migrates both and marks the migration done.
    let (manager, database) = try makeManager(
      harness, records: [record, other], migrated: false)
    manager.setActiveConnection(id: record.id)
    #expect(manager.isKeychainMigrated)
    #expect(harness.value(harness.key(record), synchronizable: true) != nil)

    // Another device logs out of it.
    try harness.store.delete(harness.key(record), synchronizable: true)
    manager.syncWithKeychain()

    #expect(try database.allConnections().map(\.id) == [other.id])
    #expect(manager.activeConnectionId == other.id)
  }

  @Test("before the migration has completed, a server with no item is not removed")
  func noRemovalBeforeMigration() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    harness.store.setFailure(.unexpectedStatus(-25308))
    let (manager, database) = try makeManager(harness, records: [record], migrated: false)
    harness.store.setFailure(nil)

    manager.syncWithKeychain()

    #expect(try database.allConnections().map(\.id) == [record.id])
    #expect(harness.value(harness.key(record), synchronizable: true)?.payload != nil)
  }

  @Test("with sync off, nothing is added or removed")
  func syncOffNeitherAddsNorRemoves() throws {
    let harness = KeychainHarness(syncEnabled: false)
    let record = KeychainHarness.record()
    try harness.put(KeychainHarness.payload(), synchronizable: true)

    // Migrated with no item of its own: a pass with sync on would remove it.
    let (_, database) = try makeManager(harness, records: [record])

    #expect(try database.allConnections().map(\.id) == [record.id])
  }

  @Test("logging out deletes the synced item with sync on, and only the local one with it off")
  func logoutRemovesItem() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    let (manager, _) = try makeManager(harness, records: [record], migrated: false)
    manager.setActiveConnection(id: record.id)

    manager.logout(animated: false)
    #expect(harness.store.data(for: harness.key(record), synchronizable: true) == nil)

    let offHarness = KeychainHarness(syncEnabled: false)
    try offHarness.put(KeychainHarness.payload(username: "alice"), synchronizable: true)
    let (offManager, _) = try makeManager(offHarness, records: [record], migrated: false)
    offManager.setActiveConnection(id: record.id)
    #expect(offHarness.store.data(for: offHarness.key(record), synchronizable: false) != nil)

    offManager.logout(animated: false)
    #expect(offHarness.store.data(for: offHarness.key(record), synchronizable: false) == nil)
    #expect(offHarness.store.data(for: offHarness.key(record), synchronizable: true) != nil)
  }

  @Test("signing in to a server that synced in updates its row instead of adding one")
  func loginMergesWithDiscoveredRow() throws {
    let harness = KeychainHarness()
    try harness.put(KeychainHarness.payload(username: "bob"), synchronizable: true)
    let (manager, database) = try makeManager(harness)
    let discovered = try #require(try database.allConnections().first)

    let stored = StoredConnection(
      url: KeychainHarness.url, extraHeaders: [],
      user: User(id: 3, isSuperUser: true, username: "bob"), identity: "client-cert")
    try stored.setToken("fresh", in: harness.keychain)
    try manager.login(stored)

    let records = try database.allConnections()
    #expect(records.map(\.id) == [discovered.id])
    #expect(records.first?.identity == "client-cert")
    #expect(manager.activeConnectionId == discovered.id)
    #expect(try harness.keychain.token(for: harness.key(discovered)) == "fresh")
  }

  @Test("signing in to a server without a token still writes its item")
  func loginWritesPayloadWithoutToken() throws {
    let harness = KeychainHarness()
    let (manager, database) = try makeManager(harness)
    let stored = StoredConnection(
      url: KeychainHarness.url, extraHeaders: [],
      user: User(id: 1, isSuperUser: false, username: "anon"), authMethod: ConnectionAuthMethod.none
    )

    try manager.login(stored)
    manager.syncWithKeychain()

    #expect(try database.allConnections().map(\.id) == [stored.id])
    #expect(
      try harness.keychain.payload(for: ServerKeychain.key(for: stored))?.authMethod == "none")
  }

  // MARK: Extra headers

  private static let secret = ConnectionRecord.StoredHeader(
    key: "CF-Access-Client-Secret", value: "s3cret")

  @Test("headers move from the database into the keychain, and the column is emptied")
  func headersMoveToKeychain() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record(headers: [Self.secret])
    try harness.putLegacyToken("legacy", for: harness.key(record))

    let (manager, database) = try makeManager(harness, records: [record], migrated: false)

    let payload = try #require(harness.value(harness.key(record), synchronizable: true)?.payload)
    #expect(payload.extraHeaders.map(\.value) == ["s3cret"])
    #expect(payload.token == "legacy")
    #expect(try database.connection(id: record.id)?.extraHeaders == [])
    #expect(manager.connections[record.id]?.extraHeaders.map(\.value) == ["s3cret"])
  }

  @Test("with the keychain unreadable, the column keeps the headers and still serves them")
  func headersStayWhileKeychainLocked() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record(headers: [Self.secret])
    harness.store.setFailure(.unexpectedStatus(-25308))

    let (manager, database) = try makeManager(harness, records: [record], migrated: false)

    #expect(try database.connection(id: record.id)?.extraHeaders == [Self.secret])
    #expect(manager.connections[record.id]?.extraHeaders.map(\.value) == ["s3cret"])

    harness.store.setFailure(nil)
    manager.syncWithKeychain()
    #expect(try database.connection(id: record.id)?.extraHeaders == [])
  }

  @Test("column headers override the item's, since they are the newer copy")
  func columnHeadersWin() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record(headers: [Self.secret])
    try harness.put(
      KeychainHarness.payload(
        username: "alice", headers: [.init(id: UUID(), key: "X-Old", value: "old")]),
      synchronizable: true)

    let result = try harness.keychain.reconcile(records: [record], pruneMissing: true)

    #expect(result.payloads[record.id]?.extraHeaders.map(\.key) == ["CF-Access-Client-Secret"])
    #expect(result.payloads[record.id]?.token == "synced-token")
  }

  @Test("editing headers writes the keychain, keeps the token and leaves the column empty")
  func setExtraHeadersWritesKeychain() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    try harness.putLegacyToken("legacy", for: harness.key(record))
    let (manager, database) = try makeManager(harness, records: [record], migrated: false)
    manager.setActiveConnection(id: record.id)

    manager.setExtraHeaders([Connection.HeaderValue(key: "X-New", value: "v")])

    let payload = try #require(try harness.keychain.payload(for: harness.key(record)))
    #expect(payload.extraHeaders.map(\.key) == ["X-New"])
    #expect(payload.token == "legacy")
    #expect(try database.connection(id: record.id)?.extraHeaders == [])
    #expect(manager.connections[record.id]?.extraHeaders.map(\.key) == ["X-New"])
  }

  @Test("an edit the keychain refuses is kept in the column and moved on the next pass")
  func refusedHeaderEditIsKept() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    let (manager, database) = try makeManager(harness, records: [record], migrated: false)
    manager.setActiveConnection(id: record.id)

    harness.store.setFailure(.unexpectedStatus(-25308))
    manager.setExtraHeaders([Connection.HeaderValue(key: "X-New", value: "v")])
    #expect(try database.connection(id: record.id)?.extraHeaders.map(\.key) == ["X-New"])

    harness.store.setFailure(nil)
    manager.syncWithKeychain()
    #expect(
      try harness.keychain.payload(for: harness.key(record))?.extraHeaders.map(\.key) == ["X-New"])
    #expect(try database.connection(id: record.id)?.extraHeaders == [])
    #expect(manager.connections[record.id]?.extraHeaders.map(\.key) == ["X-New"])
  }

  @Test("a header edit from another device shows after the next pass")
  func remoteHeaderEditIsPickedUp() throws {
    let harness = KeychainHarness()
    let record = KeychainHarness.record()
    let (manager, _) = try makeManager(harness, records: [record], migrated: false)

    var payload = try #require(try harness.keychain.payload(for: harness.key(record)))
    payload.extraHeaders = [.init(id: UUID(), key: "X-Remote", value: "r")]
    try harness.put(payload, synchronizable: true)
    manager.syncWithKeychain()

    #expect(manager.connections[record.id]?.extraHeaders.map(\.key) == ["X-Remote"])
  }

  @Test("a discovered server's headers come from the keychain, not the row")
  func discoveredHeadersStayInKeychain() throws {
    let harness = KeychainHarness()
    try harness.put(
      KeychainHarness.payload(headers: [.init(id: UUID(), key: "X-A", value: "b")]),
      synchronizable: true)

    let (manager, database) = try makeManager(harness)

    let record = try #require(try database.allConnections().first)
    #expect(record.extraHeaders == [])
    #expect(manager.connections[record.id]?.extraHeaders.map(\.key) == ["X-A"])
  }
}
