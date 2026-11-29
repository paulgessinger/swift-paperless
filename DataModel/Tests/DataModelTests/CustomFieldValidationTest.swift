//
//  CustomFieldValidationTest.swift
//  DataModel
//

import DataModel
import Testing

@Suite
struct CustomFieldValidationTest {
  @Test(arguments: [
    ("Note", true), ("", false), ("  ", false),
    (String(repeating: "a", count: 128), true), (String(repeating: "a", count: 129), false),
    // One character, two code points each.
    (String(repeating: "e\u{301}", count: 64), true),
    (String(repeating: "e\u{301}", count: 65), false),
  ])
  func name(name: String, valid: Bool) {
    #expect(ProtoCustomField(name: name).isValid == valid)
  }

  @Test(arguments: [
    ([], false), (["Open"], true), (["Open", ""], false), (["Open", " "], false),
  ])
  func selectOptions(labels: [String], valid: Bool) {
    let field = ProtoCustomField(
      name: "Status", dataType: .select,
      extraData: .init(selectOptions: labels.map { .init(id: "", label: $0) }))
    #expect(field.isValid == valid)
  }

  @Test(
    arguments: [
      (nil, true), ("", true), ("EUR", true), ("eur", false), ("EU", false), ("EURO", false),
      ("E1R", false),
    ] as [(String?, Bool)])
  func currency(currency: String?, valid: Bool) {
    let field = ProtoCustomField(
      name: "Total", dataType: .monetary, extraData: .init(defaultCurrency: currency))
    #expect(field.isValid == valid)
  }

  @Test("Extra data of another type doesn't matter")
  func unrelatedExtraData() {
    #expect(
      ProtoCustomField(
        name: "Note", dataType: .string,
        extraData: .init(selectOptions: [.init(id: "", label: "")], defaultCurrency: "x")
      ).isValid)
  }

  @Test(arguments: [
    (CustomFieldDataType.select, false, true), (.select, true, false), (.string, true, true),
  ])
  func editable(dataType: CustomFieldDataType, unreadable: Bool, editable: Bool) {
    let field = CustomField(
      id: 1, name: "Status", dataType: dataType,
      extraData: .init(
        selectOptions: [.init(id: "a", label: "Open")], hasUnreadableSelectOptions: unreadable))
    #expect(field.isEditable == editable)
  }
}
