import Testing

@testable import DataModel

@Suite
struct DocumentFieldTest {
  @Test(
    "Every web UI key has its own case and round-trips",
    arguments: [
      "title", "created", "added", "tag", "correspondent", "documenttype", "storagepath", "note",
      "owner", "shared", "asn", "pagecount",
    ])
  func builtIn(key: String) {
    let field = DocumentField(rawValue: key)
    // Equality compares raw values, so it wouldn't tell `.other` apart.
    if case .other = field { Issue.record("\(key) has no case") }
    #expect(field.rawValue == key)
  }

  @Test("Custom field keys carry the id")
  func customField() {
    #expect(DocumentField(rawValue: "custom_field_12") == .customField(12))
    #expect(DocumentField.customField(12).rawValue == "custom_field_12")
  }

  @Test(
    "Unknown keys are kept as they are",
    arguments: [
      "", "later_version", "custom_field_", "custom_field_x", "custom_field_-1",
      "custom_field_007", "custom_field_+1", "custom_field_99999999999999999999999",
    ])
  func unknown(key: String) {
    #expect(DocumentField(rawValue: key) == .other(key))
    #expect(DocumentField(rawValue: key).rawValue == key)
  }
}
