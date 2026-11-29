import DataModel
import Foundation
import Testing

@testable import Persistence

@Suite("Document titles")
struct DocumentTitleTests {
  private let server = UUID()
  private let other = UUID()

  private func document(_ id: UInt, _ title: String) -> Document {
    Document(id: id, title: title, created: Date(timeIntervalSince1970: 1000), tags: [])
  }

  @Test("Titles cover the cached documents of one server and follow changes")
  func observes() async throws {
    let database = try Persistence.Database.seeded(serverID: server)
    try database.upsertConnection(
      ConnectionRecord(
        id: other, url: URL(string: "https://other.example.com/api/")!,
        user: .init(id: 1, isSuperUser: false, username: "alice")))
    try await database.upsertDocuments([document(1, "one"), document(2, "two")], serverID: server)
    try await database.upsertDocuments([document(3, "elsewhere")], serverID: other)

    var titles = database.observeDocumentTitles(serverID: server, ids: [1, 3, 4])
      .makeAsyncIterator()
    #expect(try await titles.next() == [1: "one"])

    try await database.upsertDocuments([document(1, "renamed")], serverID: server)
    #expect(try await titles.next() == [1: "renamed"])

    try await database.upsertDocuments([document(4, "four")], serverID: server)
    #expect(try await titles.next() == [1: "renamed", 4: "four"])

    try await database.deleteDocuments(serverID: server, removedIDs: [1])
    #expect(try await titles.next() == [4: "four"])
  }

  @Test("Writes that change no title aren't delivered")
  func staysQuiet() async throws {
    let database = try Persistence.Database.seeded(serverID: server)
    try await database.upsertDocuments([document(1, "one")], serverID: server)
    var titles = database.observeDocumentTitles(serverID: server, ids: [1]).makeAsyncIterator()
    #expect(try await titles.next() == [1: "one"])

    var changed = document(1, "one")
    changed.asn = 5
    try await database.upsertDocuments([changed, document(2, "two")], serverID: server)
    try await database.upsertDocuments([document(1, "renamed")], serverID: server)
    #expect(try await titles.next() == [1: "renamed"])
  }
}
