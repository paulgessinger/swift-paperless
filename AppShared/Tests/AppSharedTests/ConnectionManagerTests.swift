import DataModel
import Foundation
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite
struct ConnectionManagerTests {
  @Test("Clearing needs-auth survives a row write that follows before the observer")
  func clearNeedsAuthThenSetAuthMethod() throws {
    let database = try Database.inMemory()
    let stored = StoredConnection(
      url: URL(string: "https://example.com/api/")!,
      extraHeaders: [],
      user: User(id: 1, isSuperUser: false, username: "a"))
    try database.upsertConnection(stored.toRecord(needsAuth: true))

    let manager = ConnectionManager(database: database, previewMode: false)
    #expect(manager.needsAuth(for: stored.id))

    // The re-auth sheet's sequence, run without yielding to the observer.
    manager.clearNeedsAuth(for: stored.id)
    manager.setAuthMethod(.password, for: stored.id)

    #expect(!manager.needsAuth(for: stored.id))
    let record = try #require(try database.allConnections().first { $0.id == stored.id })
    #expect(!record.needsAuth)
  }
}
