import Foundation
import Testing

@testable import Persistence

@Suite("Field selections")
struct FieldSelectionTests {
  private let server = UUID()
  private let other = UUID()

  private func makeDatabase() throws -> Persistence.Database {
    let database = try Persistence.Database.seeded(serverID: server)
    try database.upsertConnection(
      ConnectionRecord(
        id: other, url: URL(string: "https://other.example.com/api/")!,
        user: .init(id: 1, isSuperUser: false, username: "alice")))
    return database
  }

  private func selections(
    _ database: Persistence.Database, _ serverID: UUID
  ) async throws -> [String: [String]] {
    for try await value in database.observeFieldSelections(serverID: serverID) { return value }
    return [:]
  }

  @Test("Setting replaces one surface of one server, keeping the order")
  func setReplaces() async throws {
    let database = try makeDatabase()
    #expect(try await selections(database, server).isEmpty)

    try await database.setFieldSelection(["a"], surface: "detail", serverID: other)
    try await database.setFieldSelection(["a"], surface: "list", serverID: server)
    try await database.setFieldSelection(["b", "a"], surface: "detail", serverID: server)
    try await database.setFieldSelection(
      ["c", "unknown", "a"], surface: "detail", serverID: server)

    #expect(
      try await selections(database, server) == ["detail": ["c", "unknown", "a"], "list": ["a"]])
    #expect(try await selections(database, other) == ["detail": ["a"]])
  }

  @Test("An empty selection is stored, nil goes back to the default")
  func emptyIsNotDefault() async throws {
    let database = try makeDatabase()
    try await database.setFieldSelection([], surface: "detail", serverID: server)
    #expect(try await selections(database, server) == ["detail": []])

    try await database.setFieldSelection(nil, surface: "detail", serverID: server)
    #expect(try await selections(database, server).isEmpty)
  }

  @Test("Selections survive a cache wipe, removing the server drops them")
  func survivesWipeNotServerRemoval() async throws {
    let database = try makeDatabase()
    try await database.setFieldSelection(["a"], surface: "detail", serverID: server)

    try await database.clearCache()
    #expect(try await selections(database, server) == ["detail": ["a"]])

    try database.deleteConnection(id: server)
    #expect(try await selections(database, server).isEmpty)
  }

  @Test("A live selection follows writes")
  func observes() async throws {
    let database = try makeDatabase()
    var iterator = database.observeFieldSelections(serverID: server).makeAsyncIterator()
    #expect(try await iterator.next() == [:])
    try await database.setFieldSelection(["a"], surface: "detail", serverID: server)
    #expect(try await iterator.next() == ["detail": ["a"]])
  }
}
