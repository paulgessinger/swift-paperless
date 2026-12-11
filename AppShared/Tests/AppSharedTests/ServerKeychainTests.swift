import Common
import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite
struct ServerKeychainTests {
  private static let secret = ConnectionRecord.StoredHeader(
    key: "CF-Access-Client-Secret", value: "s3cret")

  // MARK: Payload

  @Test("a version 1 payload, with name and user details, still decodes")
  func versionOnePayloadDecodes() throws {
    let json = """
      {"v":1,"url":"https://x/api/","username":"a","user_id":3,"is_superuser":true,
       "groups":[1],"token":"t","extra_headers":[],"friendly_name":"Home","auth_method":"token"}
      """
    let value = ServerKeychainValue(data: Data(json.utf8))
    #expect(value.payload?.token == "t")
    #expect(value.payload?.authMethod == "token")
  }

  @Test("a raw token item reads as its token, an empty one as none")
  func legacyToken() {
    #expect(ServerKeychainValue(data: Data("abc".utf8)).token == "abc")
    #expect(ServerKeychainValue(data: Data()).token == nil)
  }

  @Test("a legacy token under the exact old URL string is still found")
  func legacyKeyFallback() throws {
    let harness = try KeychainHarness(syncEnabled: false)
    let url = URL(string: "https://Paperless.Example.com:443/api")!
    try harness.putLegacyToken(
      "old", key: ServerKeychain.legacyKey(url: url, username: "alice"))
    #expect(try harness.keychain.token(url: url, username: "alice") == "old")
  }

  // MARK: First switch, from builds without the payload

  @Test("a legacy token is published synced, built with the row's sign-in method")
  func firstSwitchPublishes() async throws {
    let harness = try KeychainHarness()
    try harness.insert()
    try harness.putLegacyToken("legacy", key: harness.key())

    let manager = await harness.makeSettledManager()

    let synced = try #require(harness.value(harness.key(), synchronizable: true)?.payload)
    #expect(synced.token == "legacy")
    #expect(synced.authMethod == "token")
    #expect(harness.store.data(for: harness.key(), synchronizable: false) != nil)
    #expect(harness.keychain.isTransitionComplete)
    #expect(manager.keychainConflicts.isEmpty)
  }

  @Test("before the switch finishes, the token is read from the local item")
  func readsFallBackUntilSwitched() async throws {
    let harness = try KeychainHarness()
    let record = try harness.insert()
    try harness.putLegacyToken("legacy", key: harness.key())

    let manager = harness.makeManager()

    #expect(!harness.keychain.isTransitionComplete)
    #expect(try manager.connections[record.id]?.token(in: harness.keychain) == "legacy")
    await manager.syncWithKeychain().value
  }

  @Test("a server that signs in without credentials gets a payload without a token")
  func credentiallessServerGetsPayload() async throws {
    let harness = try KeychainHarness()
    let record = try harness.insert(authMethod: "none")

    let manager = await harness.makeSettledManager()

    #expect(harness.value(harness.key(), synchronizable: true)?.payload?.authMethod == "none")
    #expect(!manager.needsAuth(for: record.id))
  }

  @Test("a token server without an item gets no payload, and needs sign-in")
  func tokenServerWithoutItemNeedsAuth() async throws {
    let harness = try KeychainHarness()
    let record = try harness.insert(authMethod: "token")

    let manager = await harness.makeSettledManager()

    #expect(harness.store.data(for: harness.key(), synchronizable: true) == nil)
    #expect(manager.needsAuth(for: record.id))
    #expect(try harness.database.allConnections().count == 1)
  }

  // MARK: Conflicts

  @Test("a local login that differs from iCloud's is a conflict, and neither is written")
  func differingLoginsConflict() async throws {
    let harness = try KeychainHarness()
    let record = try harness.insert()
    try harness.put(token: "icloud", key: harness.key(), synchronizable: true)
    try harness.putLegacyToken("device", key: harness.key())
    let writes = harness.store.writeCount

    let manager = await harness.makeSettledManager()

    #expect(manager.keychainConflicts.map(\.username) == ["alice"])
    #expect(harness.store.writeCount == writes)
    #expect(!harness.keychain.isTransitionComplete)
    // The iCloud login is used meanwhile.
    #expect(try manager.connections[record.id]?.token(in: harness.keychain) == "icloud")
  }

  @Test("choosing this device's login replaces the iCloud one")
  func resolveWithThisDevice() async throws {
    let harness = try KeychainHarness()
    try harness.insert()
    try harness.put(token: "icloud", key: harness.key(), synchronizable: true)
    try harness.putLegacyToken("device", key: harness.key())
    let manager = await harness.makeSettledManager()
    let conflict = try #require(manager.keychainConflicts.first)

    try await manager.resolve(conflict, useICloud: false)

    #expect(harness.value(harness.key(), synchronizable: true)?.token == "device")
    #expect(manager.keychainConflicts.isEmpty)
    #expect(harness.keychain.isTransitionComplete)
  }

  @Test("choosing the iCloud login leaves it, and settles the conflict")
  func resolveWithICloud() async throws {
    let harness = try KeychainHarness()
    try harness.insert()
    try harness.put(token: "icloud", key: harness.key(), synchronizable: true)
    try harness.putLegacyToken("device", key: harness.key())
    let manager = await harness.makeSettledManager()
    let conflict = try #require(manager.keychainConflicts.first)

    try await manager.resolve(conflict, useICloud: true)

    #expect(harness.value(harness.key(), synchronizable: true)?.token == "icloud")
    #expect(manager.keychainConflicts.isEmpty)
    #expect(harness.keychain.isTransitionComplete)
  }

  @Test("equal logins are no conflict")
  func equalLoginsAreFine() async throws {
    let harness = try KeychainHarness()
    try harness.insert()
    try harness.put(token: "same", key: harness.key(), synchronizable: true)
    try harness.putLegacyToken("same", key: harness.key())

    let manager = await harness.makeSettledManager()

    #expect(manager.keychainConflicts.isEmpty)
    #expect(harness.keychain.isTransitionComplete)
  }

  // MARK: Discovery

  @Test("a synced server is added with its URL and username and default local settings")
  func discoveryAddsServer() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    try harness.put(
      token: "t", headers: [.init(id: UUID(), key: "X-A", value: "b")], authMethod: "password",
      key: harness.key(username: "bob"), synchronizable: true)

    let manager = harness.makeManager()

    let record = try #require(try harness.database.allConnections().first)
    #expect(record.url == KeychainHarness.url)
    #expect(record.user.username == "bob")
    #expect(record.friendlyName == nil)
    #expect(record.identity == nil)
    #expect(record.authMethod == "password")
    #expect(record.extraHeaders == [])
    #expect(record.offlineBrowsingMode == "recentlyBrowsed")
    // Not made active: onboarding offers it.
    #expect(manager.activeConnectionId == nil)
    #expect(manager.connections[record.id]?.extraHeaders.map(\.key) == ["X-A"])
    #expect(try manager.connections[record.id]?.token(in: harness.keychain) == "t")
    await manager.syncWithKeychain().value
  }

  @Test("a server already here under an equivalent URL is not added again")
  func discoveryMatchesNormalisedURL() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert(url: URL(string: "HTTPS://PAPERLESS.example.com/api")!)
    try harness.put(token: "t", key: harness.key(), synchronizable: true)

    let manager = await harness.makeSettledManager()
    await manager.syncWithKeychain().value

    #expect(try harness.database.allConnections().map(\.id) == [record.id])
  }

  @Test("an item gone between listing and reading is skipped, and nothing is written")
  func vanishedItemIsSkipped() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    try harness.put(token: "t", key: harness.key(username: "bob"), synchronizable: true)
    harness.store.vanishOnRead(harness.key(username: "bob"), synchronizable: true)
    let writes = harness.store.writeCount

    _ = await harness.makeSettledManager()

    #expect(try harness.database.allConnections().isEmpty)
    #expect(harness.store.writeCount == writes)
  }

  @Test("with sync off, nothing is discovered")
  func syncOffDiscoversNothing() async throws {
    let harness = try KeychainHarness(syncEnabled: false)
    harness.markApplied()
    try harness.put(token: "t", key: harness.key(username: "bob"), synchronizable: true)

    _ = await harness.makeSettledManager()

    #expect(try harness.database.allConnections().isEmpty)
  }

  // MARK: Missing items and removal

  @Test("a server whose item disappeared stays, with its cache, and needs sign-in")
  func missingItemNeverRemoves() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert()
    try harness.put(token: "t", key: harness.key(), synchronizable: true)
    let manager = await harness.makeSettledManager()
    #expect(!manager.needsAuth(for: record.id))

    try harness.store.delete(harness.key(), synchronizable: true)
    await manager.syncWithKeychain().value

    #expect(try harness.database.allConnections().map(\.id) == [record.id])
    #expect(manager.needsAuth(for: record.id))
  }

  @Test("removing from this device keeps the iCloud item and stops rediscovery")
  func removeFromThisDevice() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert()
    try harness.put(token: "t", key: harness.key(), synchronizable: true)
    let manager = await harness.makeSettledManager()
    manager.setActiveConnection(id: record.id)

    try manager.removeFromThisDevice(animated: false)
    await manager.syncWithKeychain().value

    #expect(try harness.database.allConnections().isEmpty)
    #expect(harness.value(harness.key(), synchronizable: true)?.token == "t")

    // Signing in again by hand clears the dismissal.
    try manager.login(KeychainHarness.login())
    #expect(try !harness.database.isDismissed(url: KeychainHarness.url, username: "alice"))
  }

  @Test("with sync off, a failed keychain delete removes nothing")
  func failedLocalDeleteKeepsServer() async throws {
    let harness = try KeychainHarness(syncEnabled: false)
    harness.markApplied()
    let record = try harness.insert()
    try harness.put(token: "t", key: harness.key(), synchronizable: false)
    let manager = await harness.makeSettledManager()
    manager.setActiveConnection(id: record.id)

    harness.store.setFailure(.unexpectedStatus(-25308))
    #expect(throws: ServerRemovalError.self) { try manager.removeFromThisDevice(animated: false) }
    harness.store.setFailure(nil)

    #expect(try harness.database.allConnections().map(\.id) == [record.id])
    #expect(manager.activeConnectionId == record.id)
  }

  @Test("removing the saved login from iCloud keeps the server, which then needs sign-in")
  func removeSavedLogin() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert()
    try harness.put(token: "t", key: harness.key(), synchronizable: true)
    let manager = await harness.makeSettledManager()

    try manager.removeSavedLoginFromICloud(id: record.id)

    #expect(harness.store.data(for: harness.key(), synchronizable: true) == nil)
    #expect(try harness.database.allConnections().map(\.id) == [record.id])
    #expect(manager.needsAuth(for: record.id))
  }

  // MARK: Sign-in

  @Test("signing in to a server that synced in updates its row")
  func loginMergesWithDiscoveredRow() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    try harness.put(token: "old", key: harness.key(), synchronizable: true)
    let manager = await harness.makeSettledManager()
    let discovered = try #require(try harness.database.allConnections().first)

    try manager.login(
      KeychainHarness.login(url: URL(string: "https://paperless.example.com:443/api")!))

    #expect(try harness.database.allConnections().map(\.id) == [discovered.id])
    #expect(manager.activeConnectionId == discovered.id)
    #expect(harness.value(harness.key(), synchronizable: true)?.token == "fresh")
  }

  @Test("a re-auth as someone else writes nothing")
  func reauthMismatchWritesNothing() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert()
    try harness.put(token: "t", key: harness.key(), synchronizable: true)
    let manager = await harness.makeSettledManager()
    let writes = harness.store.writeCount

    #expect(throws: ConnectionManager.ReauthError.self) {
      try manager.reauthenticate(record.id, with: KeychainHarness.login(username: "mallory"))
    }
    #expect(harness.store.writeCount == writes)

    try manager.reauthenticate(record.id, with: KeychainHarness.login())
    #expect(harness.value(harness.key(), synchronizable: true)?.token == "fresh")
  }

  @Test("renaming doesn't write the keychain")
  func renameStaysLocal() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert()
    try harness.put(token: "t", key: harness.key(), synchronizable: true)
    let manager = await harness.makeSettledManager()
    manager.setActiveConnection(id: record.id)
    let writes = harness.store.writeCount

    manager.setFriendlyName("Renamed")

    #expect(harness.store.writeCount == writes)
    #expect(try harness.database.connection(id: record.id)?.friendlyName == "Renamed")
  }

  // MARK: Extra headers

  @Test("headers move into the keychain, and the column is emptied")
  func headersMove() async throws {
    let harness = try KeychainHarness()
    let record = try harness.insert(headers: [Self.secret])
    try harness.putLegacyToken("legacy", key: harness.key())

    let manager = await harness.makeSettledManager()

    let payload = try #require(harness.value(harness.key(), synchronizable: true)?.payload)
    #expect(payload.extraHeaders.map(\.value) == ["s3cret"])
    #expect(payload.token == "legacy")
    #expect(try harness.database.connection(id: record.id)?.extraHeaders == [])
    #expect(manager.connections[record.id]?.extraHeaders.map(\.value) == ["s3cret"])
  }

  @Test("of two legacy rows with different headers, the second keeps its own")
  func legacyDuplicatesKeepHeaders() async throws {
    let harness = try KeychainHarness()
    let other = ConnectionRecord.StoredHeader(key: "X-Other", value: "o")
    let first = try harness.insert(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, headers: [Self.secret])
    let second = try harness.insert(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, headers: [other])
    try harness.putLegacyToken("legacy", key: harness.key())

    let manager = await harness.makeSettledManager()

    #expect(try harness.database.connection(id: first.id)?.extraHeaders == [])
    #expect(try harness.database.connection(id: second.id)?.extraHeaders == [other])
    #expect(manager.connections[second.id]?.extraHeaders.map(\.key) == ["X-Other"])
    #expect(manager.connections[first.id]?.extraHeaders.map(\.key) == ["CF-Access-Client-Secret"])
  }

  @Test("an edit the keychain refuses stays pending, wins meanwhile, and is written later")
  func pendingEditSurvivesFailure() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert()
    try harness.put(
      token: "t", headers: [.init(id: UUID(), key: "X-Old", value: "o")], key: harness.key(),
      synchronizable: true)
    let manager = await harness.makeSettledManager()
    manager.setActiveConnection(id: record.id)

    harness.store.setFailure(.unexpectedStatus(-25308))
    manager.setExtraHeaders([])
    await manager.syncWithKeychain().value
    #expect(try harness.database.connection(id: record.id)?.pendingExtraHeaders == [])
    #expect(manager.connections[record.id]?.extraHeaders == [])

    harness.store.setFailure(nil)
    await manager.syncWithKeychain().value

    let payload = try #require(harness.value(harness.key(), synchronizable: true)?.payload)
    #expect(payload.extraHeaders.isEmpty)
    #expect(payload.token == "t")
    #expect(try harness.database.connection(id: record.id)?.pendingExtraHeaders == nil)
    #expect(manager.connections[record.id]?.extraHeaders == [])
  }

  @Test("a header edit for a server whose item vanished isn't written as a tokenless payload")
  func headerEditDoesNotCreateItem() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert()
    let manager = await harness.makeSettledManager()
    manager.setActiveConnection(id: record.id)

    manager.setExtraHeaders([Connection.HeaderValue(key: "X", value: "y")])
    await manager.syncWithKeychain().value

    #expect(harness.store.data(for: harness.key(), synchronizable: true) == nil)
    #expect(try harness.database.connection(id: record.id)?.pendingExtraHeaders?.count == 1)
  }

  // MARK: The toggle

  @Test("turning sync off copies to local items first, and leaves the iCloud ones alone")
  func turnOff() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    let record = try harness.insert()
    try harness.put(token: "t", key: harness.key(), synchronizable: true)
    let synced = harness.store.data(for: harness.key(), synchronizable: true)
    let manager = await harness.makeSettledManager()

    try await manager.setKeychainSyncEnabled(false)

    #expect(!manager.isKeychainSyncEnabled)
    #expect(harness.value(harness.key(), synchronizable: false)?.token == "t")
    #expect(harness.store.data(for: harness.key(), synchronizable: true) == synced)
    #expect(try manager.connections[record.id]?.token(in: harness.keychain) == "t")
    #expect(!manager.needsAuth(for: record.id))
  }

  @Test("if a local copy fails, sync stays on")
  func turnOffFails() async throws {
    let harness = try KeychainHarness()
    harness.markApplied()
    try harness.insert()
    try harness.put(token: "t", key: harness.key(), synchronizable: true)
    let manager = await harness.makeSettledManager()

    harness.store.setFailure(.unexpectedStatus(-25308))
    await #expect(throws: KeychainSyncSwitchError.self) {
      try await manager.setKeychainSyncEnabled(false)
    }
    harness.store.setFailure(nil)

    #expect(manager.isKeychainSyncEnabled)
    #expect(harness.keychain.mode == .synced)
  }

  @Test("turning sync on publishes local-only servers and adds the other devices'")
  func turnOn() async throws {
    let harness = try KeychainHarness(syncEnabled: false)
    harness.markApplied()
    try harness.insert()
    try harness.put(token: "mine", key: harness.key(), synchronizable: false)
    try harness.put(token: "theirs", key: harness.key(username: "bob"), synchronizable: true)
    let manager = await harness.makeSettledManager()

    try await manager.setKeychainSyncEnabled(true)

    #expect(manager.isKeychainSyncEnabled)
    #expect(harness.value(harness.key(), synchronizable: true)?.token == "mine")
    #expect(
      try harness.database.allConnections().map(\.user.username).sorted() == ["alice", "bob"])
    #expect(harness.keychain.isTransitionComplete)
  }
}
