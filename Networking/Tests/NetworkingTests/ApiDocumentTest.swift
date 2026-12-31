//
//  ApiDocumentTest.swift
//  Networking
//
//  Created by Paul Gessinger on 02.01.25.
//
import Common
import DataModel
import Foundation
import Testing

@testable import Networking

private let tz = TimeZone(secondsFromGMT: 60 * 60)!
private let decoder = makeDecoder(tz: tz)

@Suite
struct ApiDocumentTest {
  private func decode(duplicates: Any?) throws -> Document {
    let data = try #require(testData("Data/Document/full.json"))
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    json["duplicate_documents"] = duplicates
    let patched = try JSONSerialization.data(withJSONObject: json)
    return try decoder.decode(ApiDocument.self, from: patched).domain
  }

  @Test("Duplicates decode, including a trashed one")
  func testDecodeDuplicates() throws {
    let document = try decode(duplicates: [
      ["id": 28, "title": "Statement", "deleted_at": NSNull()],
      ["id": 12, "title": "Scan", "deleted_at": "2026-04-18T07:46:56.306241Z"],
    ])

    let duplicates = try #require(document.duplicates)
    #expect(duplicates.map(\.id) == [28, 12])
    #expect(duplicates[0].title == "Statement")
    #expect(duplicates[0].deletedAt == nil)
    #expect(duplicates[1].deletedAt != nil)
  }

  @Test("Duplicates are unknown on a backend without the field")
  func testDecodeDuplicatesAbsent() throws {
    #expect(try decode(duplicates: nil).duplicates == nil)
  }

  @Test
  func testDecodeNonNil() throws {
    let data = try #require(testData("Data/Document/full.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document.id == 2724)
    #expect(document.correspondent == 123)
    #expect(document.documentType == 5)
    #expect(document.storagePath == 1)
    #expect(document.title == "Quittung")
    #expect(document.tags == [1, 2, 3])

    #expect(
      dateApprox(
        document.created, datetime(year: 2024, month: 12, day: 21, hour: 0, minute: 0, second: 0)))
    #expect(
      try dateApprox(
        #require(document.modified),
        datetime(year: 2024, month: 12, day: 21, hour: 21, minute: 41, second: 49, tz: tz)))
    #expect(
      try dateApprox(
        #require(document.added),
        datetime(year: 2024, month: 12, day: 21, hour: 21, minute: 26, second: 36, tz: tz)))

    #expect(document.asn == 666)
    #expect(document.owner == Owner.user(2))
    #expect(document.notes.count == 1)
    // Raw note rows give the author only as an id, so they aren't kept.
    #expect(document.notes.notes == nil)

    #expect(document.originalFileName == "original.pdf")
    #expect(document.archivedFileName == "archived.pdf")

    // No permissions by default
    #expect(document.permissions == nil)
  }

  @Test("Tests that new notes are correctly decoded")
  // After bundled notes payload changed: https://github.com/paperless-ngx/paperless-ngx/pull/8948
  func testNewNotesDecode() throws {
    let data = try #require(testData("Data/Document/full_new_notes.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document.id == 2724)
    #expect(document.correspondent == 123)
    #expect(document.documentType == 5)
    #expect(document.storagePath == 1)
    #expect(document.title == "Quittung")
    #expect(document.tags == [1, 2, 3])

    #expect(
      dateApprox(
        document.created, datetime(year: 2024, month: 12, day: 21, hour: 0, minute: 0, second: 0)))
    #expect(
      try dateApprox(
        #require(document.modified),
        datetime(year: 2024, month: 12, day: 21, hour: 21, minute: 41, second: 49, tz: tz)))
    #expect(
      try dateApprox(
        #require(document.added),
        datetime(year: 2024, month: 12, day: 21, hour: 21, minute: 26, second: 36, tz: tz)))

    #expect(document.asn == 666)
    #expect(document.owner == Owner.user(2))
    #expect(document.notes.count == 1)
    #expect(document.notes.notes == nil)

    // No permissions by default
    #expect(document.permissions == nil)
  }

  @Test("Decodes the versions array from a multi-version document payload")
  func testVersionsDecode() throws {
    let data = try #require(testData("Data/Document/document_versions.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document.id == 16)
    #expect(document.title == "Versioned sample document")
    #expect(document.notes.count == 2)
    // The 2.15+ shape: the same list `/notes/` returns.
    let notes = try #require(document.notes.notes)
    #expect(notes.map(\.id) == [16, 17])
    #expect(notes.first?.user?.username == "testuser")
    #expect(document.customFields.count == 2)
    #expect(document.versions.count == 2)

    let v2 = try #require(document.versions.first { $0.id == 35 })
    #expect(v2.label == "V2")
    #expect(
      v2.checksum
        == "e01dfa2f3493d94fe91cc0d92652d5ecbf58e6b4d641c68d92e3d14c861ef1c2")
    #expect(v2.isRoot == false)

    let v1 = try #require(document.versions.first { $0.id == 16 })
    #expect(v1.label == "V1")
    #expect(
      v1.checksum
        == "501ebfb7eadb0278de132157b4728a3e52c772a95396258422ea010836774846")
    #expect(v1.isRoot == true)

    // V2 was added after V1, so it's the current version.
    #expect(document.currentVersionID == 35)
    #expect(document.rootVersionID == 16)
  }

  @Test("Older backends without a `versions` field produce an empty array")
  func testVersionsAbsent() throws {
    let data = try #require(testData("Data/Document/full.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document.versions.isEmpty)
    // Fallback: doc id == root version id server-side, so both resolvers
    // return the document id when the versions array is empty.
    #expect(document.currentVersionID == document.id)
    #expect(document.rootVersionID == document.id)
  }

  @Test("Tests that the user_can_change field is correctly decoded, even if not present")
  func testDecodesWithoutUserCanChange() throws {
    // `full_perms=true` responses omit `user_can_change` entirely; the domain no
    // longer models it, but the payload must still decode.
    let data = try #require(testData("Data/Document/full_no_user_can_change.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain
    #expect(document.id != 0)
  }

  @Test("Tests that the user_can_change field is correctly decoded, even if it is false")
  func testDecodesWithUserCanChangePresent() throws {
    // Backends without `full_perms` still send the field. It is an unknown key
    // now, which must be ignored rather than fail the decode.
    let data = try #require(testData("Data/Document/full_no_user_can_change_false.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain
    #expect(document.id != 0)
  }

  @Test
  func testSetPermissionsKey() throws {
    var document = Document(id: 123, title: "hallo", created: .now, tags: [])
    document.added = .now
    document.modified = .now
    document.permissions = Permissions(
      view: Permissions.Set(users: [1], groups: [2]),
      change: Permissions.Set(users: [3], groups: [4]))

    let json = try JSONEncoder().encode(
      ApiDocumentUpdate(from: document, changing: Set(WritableDocumentField.allCases)))

    struct Helper: Decodable {
      var set_permissions: Permissions
    }

    let decoded = try JSONDecoder().decode(Helper.self, from: json)
    #expect(decoded.set_permissions == document.permissions)

    let string = try #require(String(data: json, encoding: .utf8))

    let absent = { (key: String) -> Bool in
      let ex = try Regex("\"\(key)\":")
      return string.contains(ex) == false
    }

    #expect(try absent("notes"))
    #expect(try absent("user_can_change"))
    #expect(try absent("permissions"))
    #expect(try absent("added"))
    #expect(try absent("modified"))
    #expect(try absent("original_file_name"))
    #expect(try absent("archived_file_name"))
  }

  @Test
  func testPermissionsDecode() throws {
    let data = try #require(testData("Data/Document/full_with_perms.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    let perms = try #require(document.permissions)

    #expect(perms.change == Permissions.Set(users: [1], groups: []))
    #expect(perms.view == Permissions.Set(users: [], groups: [1]))
  }

  @Test(
    "A `full_perms=true` document carries its permission sets and owner",
    .bug("https://github.com/paulgessinger/swift-paperless/issues/690", id: 690)
  )
  func testFullPermsShapeDecodesPermissionsAndOwner() throws {
    // `full_perms=true` swaps `user_can_change` for `permissions`.
    let data = try #require(testData("Data/Document/full_perms_true.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document.owner == .user(2))
    let perms = try #require(document.permissions)
    #expect(perms.view == Permissions.Set(users: [], groups: [1]))
    #expect(perms.change == Permissions.Set(users: [1], groups: []))
  }

  @Test(
    "A document without `full_perms` decodes with nil permissions",
    .bug("https://github.com/paulgessinger/swift-paperless/issues/690", id: 690)
  )
  func testNonFullPermsShapeHasNoPermissions() throws {
    // Without `full_perms` the server sends `user_can_change` and omits
    // `permissions`; the unknown key is ignored.
    let data = try #require(testData("Data/Document/full.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document.owner == .user(2))
    #expect(document.permissions == nil)
  }

  enum NilComponent: String, CaseIterable {
    case correspondent
    case documentType = "document_type"
    case storagePath = "storage_path"
    case asn = "archive_serial_number"

    var keyPath: WritableKeyPath<Document, UInt?> {
      switch self {
      case .correspondent: \.correspondent
      case .documentType: \.documentType
      case .storagePath: \.storagePath
      case .asn: \.asn
      }
    }
  }

  @Test(
    "Tests that null values are decoded as nil-valued optionals", arguments: NilComponent.allCases)
  func testNilComponentsDecode(component: NilComponent) throws {
    let data = try #require(testData("Data/Document/full.json"))
    let raw = try #require(String(data: data, encoding: .utf8))
    let ex = try Regex("\"\(component.rawValue)\": ?(.*)")
    let withNil = try #require(
      raw.replacing(ex, with: "\"\(component.rawValue)\": null,").data(using: .utf8))
    let document = try decoder.decode(ApiDocument.self, from: withNil).domain
    #expect(document[keyPath: component.keyPath] == nil)
  }

  @Test(
    "Tests that nil components are written out as literal null values",
    arguments: NilComponent.allCases)
  func testNilComponentsEncode(component: NilComponent) throws {
    let data = try #require(testData("Data/Document/full.json"))
    var document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document[keyPath: component.keyPath] != nil)
    document[keyPath: component.keyPath] = nil

    let json = try #require(
      String(
        data: JSONEncoder().encode(
          ApiDocumentUpdate(from: document, changing: Set(WritableDocumentField.allCases))),
        encoding: .utf8))
    let ex = try Regex("\"\(component.rawValue)\": ?null")

    let match = try ex.firstMatch(in: json)
    #expect(match != nil)
  }

  @Test("An update carries only the changed fields")
  func testUpdateOnlyChanged() throws {
    let document = Document(id: 123, title: "hallo", created: .now, tags: [1])
    let json = try JSONEncoder().encode(
      ApiDocumentUpdate(from: document, changing: [.title, .correspondent]))
    let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])

    #expect(object.keys.sorted() == ["correspondent", "title"])
    #expect(object["title"] as? String == "hallo")
    #expect(object["correspondent"] is NSNull)
  }

  @MainActor
  @Test("Changed custom fields are sent whole, or not at all if one is unknown")
  func testCustomFieldsUpdate() throws {
    var document = Document(id: 123, title: "hallo", created: .now, tags: [])
    document.customFields = CustomFieldRawEntryList([
      CustomFieldRawEntry(field: 1, value: .string("kept")),
      CustomFieldRawEntry(field: 2, value: .integer(5)),
    ])
    // The encoder `update(document:changing:removingInboxTags:)` sends with.
    let repository = ApiRepository(
      connection: Connection(
        url: URL(string: "https://example.com")!, token: "t", identityName: nil),
      mode: .release, contentStore: nil, urlSession: URLSession(configuration: .ephemeral))

    let json = try repository.encoder.encode(
      ApiDocumentUpdate(from: document, changing: [.customFields]))
    let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    #expect((object["custom_fields"] as? [[String: Any]])?.count == 2)

    document.customFields.values[1].value = .unknown
    // Another field can still be saved.
    _ = try repository.encoder.encode(ApiDocumentUpdate(from: document, changing: [.title]))
    #expect(throws: (any Error).self) {
      try repository.encoder.encode(ApiDocumentUpdate(from: document, changing: [.customFields]))
    }
  }

  @Test("Test owner encoding none")
  func testOwnerEncoding() throws {
    let document = Document(id: 123, title: "hallo", created: .now, tags: [], owner: .none)
    let json = try JSONEncoder().encode(
      ApiDocumentUpdate(from: document, changing: Set(WritableDocumentField.allCases)))
    let s = try #require(String(data: json, encoding: .utf8))
    #expect(s.contains("\"owner\":null"))
  }

  @Test("Test owner encoding unset")
  func testOwnerEncodingUnset() throws {
    let document = Document(id: 123, title: "hallo", created: .now, tags: [], owner: .unset)
    let json = try JSONEncoder().encode(
      ApiDocumentUpdate(from: document, changing: Set(WritableDocumentField.allCases)))
    let s = try #require(String(data: json, encoding: .utf8))
    #expect(s.contains("\"owner\":null"))
  }

  @Test("Encode document model")
  func testEncodeDocument() throws {
    let data = try #require(testData("Data/Document/full.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    let encoded = try JSONEncoder().encode(
      ApiDocumentUpdate(from: document, changing: Set(WritableDocumentField.allCases)))
    let s = try #require(String(data: encoded, encoding: .utf8))
    #expect(s.contains("\"created\":\"2024-12-21\""))
  }

  @Test("Test decoding document with custom fields")
  func testDecodeDocumentWithCustomFields() throws {
    let data = try #require(testData("Data/CustomFields/document_with_custom_fields.json"))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document.id == 3)
    #expect(document.title == "demo yo xy")
    #expect(document.owner == Owner.user(4))

    let customFields = document.customFields
    #expect(customFields.count == 10)

    #expect(customFields[0].field == 9)
    #expect(customFields[0].value == .idList([1, 6]))
    #expect(customFields[1].field == 5)
    #expect(customFields[1].value == .string("USD1000.00"))
    #expect(customFields[2].field == 6)
    #expect(customFields[2].value == .string("EUR1000.00"))
    #expect(customFields[3].field == 10)
    #expect(customFields[3].value == .string("nGAGi8292Tbzlwye"))
    #expect(customFields[4].field == 8)
    #expect(customFields[4].value == .string("https://paperless-ngx.com"))
    #expect(customFields[5].field == 4)
    #expect(customFields[5].value == .integer(42))
    #expect(customFields[6].field == 2)
    #expect(customFields[6].value == .boolean(true))
    #expect(customFields[7].field == 7)
    #expect(customFields[7].value == .string("Super duper text"))
    #expect(customFields[8].field == 3)
    #expect(customFields[8].value == .string("2025-06-25"))
    #expect(customFields[9].field == 1)
    #expect(customFields[9].value == .float(123.45))
  }

  @Test(
    "Test decoding document with date-based title",
    .bug("https://github.com/paulgessinger/swift-paperless/issues/360", id: 360)
  )
  func testDecodeDocumentWithDateTitle() throws {
    let jsonString = """
      {"id":17,"correspondent":null,"document_type":null,"storage_path":null,"title":"1990-10-21","content":"1990-10-21","tags":[1],"created":"1990-10-21","created_date":"1990-10-21","modified":"2026-01-16T19:15:49.032469Z","added":"2026-01-16T19:14:45.591218Z","deleted_at":null,"archive_serial_number":null,"original_file_name":"1990-10-21.pdf","archived_file_name":"1990-10-21 1990-10-21.pdf","owner":3,"user_can_change":true,"is_shared_by_requester":false,"notes":[],"custom_fields":[],"page_count":1,"mime_type":"application/pdf"}
      """
    let data = try #require(jsonString.data(using: .utf8))
    let document = try decoder.decode(ApiDocument.self, from: data).domain

    #expect(document.id == 17)
    #expect(document.correspondent == nil)
    #expect(document.documentType == nil)
    #expect(document.storagePath == nil)
    #expect(document.title == "1990-10-21")
    #expect(document.tags == [1])
    #expect(
      dateApprox(
        document.created,
        datetime(year: 1990, month: 10, day: 21, hour: 0, minute: 0, second: 0, tz: .current)))
    #expect(document.asn == nil)
    #expect(document.owner == Owner.user(3))
    #expect(document.customFields.isEmpty)
    #expect(document.notes.count == 0)
    #expect(document.mimeType == "application/pdf")
    // The server built `archived_file_name`; the local rebuild must match it.
    #expect(
      document.shareFilename(original: false, correspondentName: nil) == document.archivedFileName)
    #expect(
      document.shareFilename(original: true, correspondentName: nil) == "1990-10-21 1990-10-21.pdf")
    #expect(document.pageCount == 1)
  }
}
