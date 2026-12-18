import Foundation
import GRDB
import Testing

@testable import DataModel
@testable import Persistence

@Suite("Custom field writes")
struct CustomFieldWriteTests {
  private let server = UUID()
  private let other = UUID()
  private let database: Persistence.Database

  init() throws {
    database = try Database.seeded(serverID: server)
    try database.upsertConnection(
      ConnectionRecord(
        id: other, url: URL(string: "https://other.example.com/api/")!,
        user: .init(id: 2, isSuperUser: false, username: "other")))
  }

  private func select(_ options: [String], id: UInt = 1) -> CustomField {
    CustomField(
      id: id, name: "Status", dataType: .select,
      extraData: .init(selectOptions: options.map { .init(id: $0, label: $0) }))
  }

  private func document(_ id: UInt, _ entries: [CustomFieldRawEntry]) -> Document {
    Document(
      id: id, title: "Doc \(id)", asn: id,
      created: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1000)),
      tags: [1, 2], modified: Date(timeIntervalSince1970: 3000.123456), owner: .user(1),
      notes: NotesPayload(count: 2), customFields: CustomFieldRawEntryList(entries))
  }

  private func entry(_ field: UInt, _ value: CustomFieldRawValue) -> CustomFieldRawEntry {
    CustomFieldRawEntry(field: field, value: value)
  }

  private func cached(_ id: UInt, on server: UUID? = nil) async throws -> Document? {
    try await database.document(serverID: server ?? self.server, id: id)
  }

  @Test("Saving clears the values of removed options and nothing else")
  func removeOption() async throws {
    let untouched = document(2, [entry(1, .string("b")), entry(2, .string("a"))])
    let before = document(
      1, [entry(2, .string("a")), entry(1, .string("a")), entry(3, .float(1.5))])
    try await database.upsertDocuments([before, untouched], serverID: server)

    try await database.saveCustomField(
      select(["b"]), previous: select(["a", "b"]), serverID: server)

    var expected = before
    expected.customFields.values[1].value = .none
    #expect(try await cached(1) == expected)
    #expect(try await cached(2) == untouched)
    #expect(
      try await database.element(CustomFieldRecord.self, serverID: server, id: 1) == select(["b"]))
  }

  @Test("An option that this save didn't remove keeps its values")
  func unknownOption() async throws {
    let doc = document(1, [entry(1, .string("elsewhere"))])
    try await database.upsertDocuments([doc], serverID: server)

    try await database.saveCustomField(
      select(["b"]), previous: select(["a", "b"]), serverID: server)
    #expect(try await cached(1) == doc)

    try await database.saveCustomField(select([]), previous: nil, serverID: server)
    #expect(try await cached(1) == doc)
  }

  @Test("Values that aren't an option id are kept")
  func otherTypes() async throws {
    let text = CustomField(id: 1, name: "Text", dataType: .string)
    let doc = document(1, [entry(1, .string("a"))])
    try await database.upsertDocuments([doc], serverID: server)

    try await database.saveCustomField(text, previous: select(["a"]), serverID: server)
    #expect(try await cached(1) == doc)
  }

  @Test("Deleting a field drops its entry from documents, whatever the value")
  func deleteField() async throws {
    let values: [CustomFieldRawValue] = [
      .string("x"), .integer(3), .float(1.5), .boolean(true), .idList([1, 2]), .none,
    ]
    let docs = values.enumerated().map {
      document(UInt($0.offset + 1), [entry(1, $0.element), entry(11, .string("keep"))])
    }
    try await database.upsertDocuments(docs, serverID: server)
    try await database.upsertElement(
      select(["a"]), of: CustomFieldRecord.self, serverID: server)

    try await database.deleteCustomField(id: 1, serverID: server)

    for doc in docs {
      var expected = doc
      expected.customFields.values.removeFirst()
      #expect(try await cached(doc.id) == expected)
    }
    #expect(try await database.element(CustomFieldRecord.self, serverID: server, id: 1) == nil)
  }

  @Test("Another server's documents and definitions are left alone")
  func otherServer() async throws {
    let doc = document(1, [entry(1, .string("a"))])
    try await database.upsertDocuments([doc], serverID: other)
    try await database.upsertElement(select(["a"]), of: CustomFieldRecord.self, serverID: other)

    try await database.saveCustomField(select([]), previous: select(["a"]), serverID: server)
    try await database.deleteCustomField(id: 1, serverID: server)

    #expect(try await cached(1, on: other) == doc)
    #expect(
      try await database.element(CustomFieldRecord.self, serverID: other, id: 1) == select(["a"]))
  }

  @Test("A failed document rewrite also undoes the definition")
  func oneTransaction() async throws {
    let doc = document(1, [entry(1, .string("a"))])
    try await database.upsertDocuments([doc], serverID: server)
    try await database.upsertElement(select(["a"]), of: CustomFieldRecord.self, serverID: server)
    try await database.writer.write { db in
      try db.execute(
        sql: """
          CREATE TRIGGER fail_update BEFORE UPDATE ON document_custom_field
          BEGIN SELECT RAISE(ABORT, 'no'); END;
          CREATE TRIGGER fail_delete BEFORE DELETE ON document_custom_field
          BEGIN SELECT RAISE(ABORT, 'no'); END
          """)
    }

    await #expect(throws: (any Error).self) {
      try await database.saveCustomField(
        select([]), previous: select(["a"]), serverID: server)
    }
    await #expect(throws: (any Error).self) {
      try await database.deleteCustomField(id: 1, serverID: server)
    }
    #expect(
      try await database.element(CustomFieldRecord.self, serverID: server, id: 1) == select(["a"]))
    #expect(try await cached(1) == doc)
  }

  @Test("A value the app can't read is cached and read back as unknown")
  func unknownValue() async throws {
    try await database.upsertElement(
      CustomField(id: 2, name: "Text", dataType: .string), of: CustomFieldRecord.self,
      serverID: server)
    let unknown = document(1, [entry(1, .string("a")), entry(2, .unknown)])
    let plain = document(2, [entry(2, .string("b"))])
    try await database.upsertDocuments([unknown, plain], serverID: server)

    #expect(try await cached(1) == unknown)
    #expect(try await cached(2) == plain)
    let stored = try await database.writer.read {
      try String.fetchOne(
        $0, sql: "SELECT value FROM document_custom_field WHERE document_id = 1 AND field_id = 2")
    }
    #expect(stored == "{}")

    // The local filters read the value as SQL; `{}` is a value that matches no text.
    func ids(_ query: CustomFieldQuery) async throws -> [UInt]? {
      var filter = FilterState.empty
      filter.customField = query
      var iterator = database.observeLocalDocuments(
        matching: filter, searchApi: .tantivy, serverID: server, limit: 10
      ).makeAsyncIterator()
      guard case .answered(let local) = try await iterator.next() else { return nil }
      return local.documents.map(\.id).sorted()
    }
    #expect(try await ids(.expr(2, .exists, .string("true"))) == [1, 2])
    #expect(try await ids(.expr(2, .isnull, .string("true"))) == [])
    #expect(try await ids(.expr(2, .exact, .string("b"))) == [2])
    #expect(try await ids(.expr(2, .icontains, .string("b"))) == [2])
  }

  @Test("Lists aren't marked stale")
  func placement() async throws {
    let key = QueryKey(sentinel: "test")
    try await database.replaceQueryPage(
      queryKey: key, serverID: server, documents: [document(1, [entry(1, .string("a"))])],
      totalCount: 1, basis: .initial)
    let generation = { [database] in
      try await database.writer.read {
        try Int.fetchAll(
          $0,
          sql: """
            SELECT order_generation FROM query_meta
            UNION ALL SELECT order_basis FROM query_meta
            """)
      }
    }
    let before = try await generation()
    try await database.saveCustomField(select([]), previous: select(["a"]), serverID: server)
    #expect(try await cached(1)?.customFields.values.first?.value == CustomFieldRawValue.none)
    #expect(try await generation() == before)
  }
}
