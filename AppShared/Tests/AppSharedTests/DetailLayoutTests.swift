import DataModel
import Foundation
import Testing

@testable import AppShared

@Suite
struct DetailLayoutTests {
  static let customFields: [UInt: CustomField] = [
    1: .init(id: 1, name: "Paid", dataType: .date),
    2: .init(id: 2, name: "amount", dataType: .monetary),
    3: .init(id: 3, name: "Links", dataType: .documentLink),
  ]

  func visible(_ selection: [String]?, canView: Bool = true) -> [String] {
    DetailLayout.visible(
      selection: selection, customFields: Self.customFields, canViewCustomFields: canView
    ).map(\.rawValue)
  }

  @Test("The default is the keys stored for it, in this order")
  func defaults() {
    #expect(
      DetailLayout.defaults.map(\.rawValue) == [
        "asn", "correspondent", "documenttype", "created", "storagepath", "owner",
        "app:custom_fields", "tag",
      ])
    #expect(visible(nil) == DetailLayout.defaults.map(\.rawValue))
    #expect(visible([]) == [])
  }

  @Test("Keys round-trip", arguments: ["asn", "app:custom_fields", "custom_field_4", "later"])
  func keys(key: String) {
    #expect(DetailField(rawValue: key).rawValue == key)
  }

  @Test("Every field a deep link can name has an editor, except notes")
  func deepLinkTargets() {
    let withoutEditor = Route.Action.EditTarget.Field.allCases
      .filter { !DetailField($0).isEditable }
    #expect(withoutEditor == [.notes])
  }

  @Test("A selection keeps its order and skips what can't be shown")
  func selection() {
    #expect(
      visible(["tag", "custom_field_1", "custom_field_99", "later", "title", "asn", "tag"])
        == ["tag", "custom_field_1", "asn"])
  }

  @Test("Without permission custom fields are skipped, cached or not")
  func permission() {
    #expect(
      visible(["custom_field_1", "app:custom_fields"], canView: false) == ["app:custom_fields"])
    #expect(
      DetailLayout.available(customFields: Self.customFields, canViewCustomFields: false)
        == DetailLayout.defaults + DetailLayout.extras)
  }

  @Test("The extra fields can be picked, but aren't shown by default")
  func extras() {
    #expect(
      visible(["note", "asn", "pagecount", "added"]) == ["note", "asn", "pagecount", "added"])
    #expect(Set(DetailLayout.defaults).isDisjoint(with: DetailLayout.extras))
  }

  @Test("Custom fields can be picked by name, after the built-in fields")
  func available() {
    let available = DetailLayout.available(
      customFields: Self.customFields, canViewCustomFields: true)
    #expect(
      available.dropFirst(DetailLayout.defaults.count + DetailLayout.extras.count).map(\.rawValue)
        == ["custom_field_2", "custom_field_3", "custom_field_1"])
  }

  @Test("Creating documents shows the fields that can be set, in the chosen order")
  func creation() {
    func creation(
      _ keys: [String], documents: Int = 1, customFields: Bool = true, hasTags: Bool = false
    ) -> [String] {
      DetailLayout.creation(
        keys.map(DetailField.init(rawValue:)), documents: documents,
        supportsCustomFields: customFields, hasTags: hasTags
      ).map(\.rawValue)
    }
    let keys = ["custom_field_1", "owner", "asn", "note", "correspondent", "app:custom_fields"]
    #expect(creation(keys) == ["custom_field_1", "asn", "correspondent", "app:custom_fields"])
    #expect(
      creation(keys, documents: 2) == ["custom_field_1", "correspondent", "app:custom_fields"])
    #expect(creation(keys, customFields: false) == ["asn", "correspondent"])
    #expect(creation(["asn"], hasTags: true) == ["asn", "tag"])
    #expect(creation(["tag", "asn"], hasTags: true) == ["tag", "asn"])
  }

  func rows(_ keys: String..., columns: Int = 2) -> [[String]] {
    DetailLayout.rows(
      keys.map(DetailField.init(rawValue:)), columns: columns,
      isWide: { DetailLayout.isWide($0, customFields: Self.customFields) }
    ).map { $0.map(\.rawValue) }
  }

  @Test("Fields fill rows in order, and wide ones have a row to themselves")
  func packing() {
    #expect(rows() == [])
    #expect(rows("asn", "owner", "created") == [["asn", "owner"], ["created"]])
    #expect(rows("asn", "tag", "owner", "created") == [["asn"], ["tag"], ["owner", "created"]])
    #expect(rows("tag", "custom_field_3", "asn") == [["tag"], ["custom_field_3"], ["asn"]])
    #expect(rows("custom_field_1", "custom_field_2") == [["custom_field_1", "custom_field_2"]])
  }

  @Test("With one column every field has its row")
  func singleColumn() {
    #expect(rows("asn", "tag", "owner", columns: 1) == [["asn"], ["tag"], ["owner"]])
  }

  @Test("Linked documents list known titles in link order")
  func linkedDocuments() {
    let some = LinkedDocuments(ids: [3, 1, 2], titles: [1: "one", 3: "three", 9: "other"])
    #expect(some.titles == ["three", "one"])
    #expect(some.missing == 1)
    #expect(some.lines.count == 3)
    #expect(LinkedDocuments(ids: [1], titles: [1: "one"]).lines == ["one"])
    #expect(LinkedDocuments(ids: [1, 2], titles: [:]).lines.count == 1)
  }
}
