import Common
import DataModel
import Foundation
import Testing

@testable import Networking

@Suite
struct ApiDocumentSyncSnapshotTest {
  private let decoder = makeDecoder(tz: TimeZone(secondsFromGMT: 60 * 60)!)

  /// A response of paperless-ngx 3.6.0 in a zone an hour ahead of UTC.
  private func attributes() throws -> [DocumentSyncSnapshot] {
    let data = try #require(testData("Data/Document/attributes.json"))
    return try decoder.decode(ListResponse<ApiDocumentSyncSnapshot>.self, from: data)
      .results.map(\.domain)
  }

  private func values(_ attributes: DocumentSyncSnapshot) -> [UInt: CustomFieldRawValue] {
    Dictionary(uniqueKeysWithValues: attributes.customFields.map { ($0.field, $0.value) })
  }

  @Test("References, tags and owner decode")
  func references() throws {
    let all = try attributes()
    #expect(all.map(\.id) == [1, 2, 3, 4, 7])

    let first = all[0]
    #expect(first.correspondent == 1)
    #expect(first.documentType == 1)
    #expect(first.storagePath == 1)
    #expect(first.owner == .user(3))
    #expect(first.tags == [2, 5, 6, 4, 7, 1])
  }

  @Test("Null references and empty arrays decode")
  func nullsAndEmptyArrays() throws {
    let all = try attributes()

    let second = all[1]
    #expect(second.correspondent == nil)
    #expect(second.documentType == nil)
    #expect(second.storagePath == nil)
    // As in a full document: a null owner decodes to `.unset`.
    #expect(second.owner == .unset)
    #expect(second.tags == [])

    #expect(all[4].tags == [])
    #expect(all[4].customFields.isEmpty)
  }

  @Test("modified decodes to the instant, whatever the offset")
  func modified() throws {
    let modified = try #require(try attributes()[0].modified)
    let expected = try Date("2026-12-12T12:23:45Z", strategy: .iso8601).addingTimeInterval(0.685163)
    #expect(abs(modified.timeIntervalSince(expected)) < 0.0005)
  }

  @Test("Custom field values of every type decode")
  func customFields() throws {
    let all = try attributes()

    #expect(
      values(all[0]) == [
        9: .string("Nca19GW7zGQnlNSV"), 1: .string("hello"),
        10: .string("line one\nline two"), 2: .string("https://example.com/a?b=c"),
        3: .string("2024-05-06"), 4: .boolean(true), 5: .integer(42),
        // A whole number is an integer, with or without a fraction.
        6: .integer(3), 7: .string("EUR12.50"), 8: .idList([2]),
      ])
    #expect(
      values(all[2]) == [
        6: .float(2.5), 5: .integer(-7), 4: .boolean(false), 7: .string("12.5"), 1: .none,
        9: .none, 3: .none,
      ])
    #expect(
      values(all[3]) == [
        6: .float(1e-07), 7: .string("USD100.00"), 8: .idList([]), 5: .integer(0),
      ])
  }

  @Test("The values are those of the same document's full response")
  func matchesFullDocument() throws {
    // The projection's fields of a full response, decoded as both types.
    let data = try #require(testData("Data/Document/full.json"))
    let full = try decoder.decode(ApiDocument.self, from: data).domain
    let projected = try decoder.decode(ApiDocumentSyncSnapshot.self, from: data).domain

    #expect(projected == DocumentSyncSnapshot(full))
  }

  @Test("The request asks for the compared fields of every document, by id")
  func request() throws {
    let endpoint = Endpoint.documentSyncSnapshots(filter: .empty)
    let url = try #require(endpoint.url(url: URL(string: "https://example.com")!))
    let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

    #expect(url.path(percentEncoded: false) == "/api/documents/")
    #expect(
      value("fields")
        == "id,modified,correspondent,document_type,storage_path,tags,owner,custom_fields")
    #expect(value("ordering") == "id")
    #expect(value("page_size") == "25000")
    #expect(value("page") == "1")
    // A projection carries no expanded permissions.
    #expect(value("full_perms") == nil)
  }
}
