import DataModel
import Foundation
import Testing

@testable import AppShared

@Suite
struct CustomFieldFormatterTests {
  static let allTypes: [CustomField.DataType] = [
    .string, .longText, .url, .date, .boolean, .integer, .float, .monetary, .documentLink,
    .select, .other("later"),
  ]

  func display(
    _ type: CustomField.DataType, _ raw: CustomFieldRawValue?, locale: String = "en_US",
    extraData: CustomField.ExtraData = .init()
  ) -> CustomFieldDisplayValue {
    CustomFieldFormatter(locale: Locale(identifier: locale))
      .display(CustomField(id: 1, name: "Field", dataType: type, extraData: extraData), raw)
  }

  @Test("Not attached, null, empty text and an empty list are unset", arguments: allTypes)
  func unset(type: CustomField.DataType) {
    #expect(display(type, nil) == .unset)
    #expect(display(type, CustomFieldRawValue.none) == .unset)
    #expect(display(type, .string("")) == .unset)
    #expect(display(type, .idList([])) == .unset)
  }

  @Test("False and zero are values")
  func falseAndZero() {
    #expect(display(.boolean, .boolean(false)) == .boolean(false))
    #expect(display(.integer, .integer(0)) == .text("0"))
    #expect(display(.float, .integer(0)) == .text("0"))
    #expect(display(.monetary, .string("USD0.00")) == .text("$0.00"))
  }

  @Test("A value that can't be read is invalid, not unset", arguments: allTypes)
  func unreadable(type: CustomField.DataType) {
    #expect(display(type, .unknown) == .invalid)
  }

  @Test("Values that don't fit the definition are invalid")
  func invalid() {
    #expect(display(.date, .string("yesterday")) == .invalid)
    #expect(display(.monetary, .string("ABCD1")) == .invalid)
    #expect(display(.select, .string("gone")) == .invalid)
    #expect(display(.integer, .string("1")) == .invalid)
    #expect(display(.other("later"), .string("value")) == .invalid)
  }

  @Test("Text")
  func text() {
    #expect(display(.string, .string("a  b")) == .text("a  b"))
    #expect(display(.longText, .string("a\n\n b\tc ")) == .longText("a b c"))
  }

  @Test("Booleans and document links are left to the view")
  func structured() {
    #expect(display(.boolean, .boolean(true)) == .boolean(true))
    #expect(display(.documentLink, .idList([3, 1])) == .documentLinks([3, 1]))
  }

  @Test("A select shows its label")
  func select() {
    let extraData = CustomField.ExtraData(selectOptions: [.init(id: "x", label: "Label")])
    #expect(display(.select, .string("x"), extraData: extraData) == .text("Label"))
  }

  @Test(
    "URLs lose the scheme and the root slash, and keep what the user typed",
    arguments: [
      ("https://example.com/", "example.com"),
      ("https://example.com/a b?q=ü", "example.com/a b?q=ü"),
      ("ftp://host/path/", "host/path"), ("mailto:a@example.com", "mailto:a@example.com"),
    ])
  func url(raw: String, expected: String) {
    #expect(display(.url, .string(raw)) == .url(expected))
  }

  @Test("Numbers are localized but not grouped")
  func numbers() {
    #expect(display(.integer, .integer(20251)) == .text("20251"))
    #expect(display(.float, .float(12345.5)) == .text("12345.5"))
    #expect(display(.float, .float(12345.5), locale: "de_DE") == .text("12345,5"))
    #expect(display(.float, .float(0.1)) == .text("0.1"))
  }

  @Test("Monetary values use their currency, then the field's, then the locale's")
  func monetary() {
    #expect(display(.monetary, .string("EUR1234.50")) == .text("€1,234.50"))
    #expect(display(.monetary, .string("USD-12.50")) == .text("-$12.50"))
    #expect(
      display(.monetary, .string("5.00"), extraData: .init(defaultCurrency: "GBP"))
        == .text("£5.00"))
    #expect(display(.monetary, .string("5.00")) == .text("$5.00"))
    #expect(display(.monetary, .string("5.00"), locale: "en") == .text("5.00"))
  }

  @Test("Dates use the locale's short style")
  func date() {
    #expect(display(.date, .string("2025-06-15")) == .text("6/15/25"))
    #expect(display(.date, .string("2025-06-15"), locale: "de_DE") == .text("15.06.25"))
  }
}
