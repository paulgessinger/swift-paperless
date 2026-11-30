import AppShared
import DataModel
import Foundation
import Networking
import SwiftUI
import Testing

@testable import AppViews

/// Each test states the behavior we want; `withKnownIssue` marks the current bug.
@MainActor
@Suite(.serialized)
struct CustomFieldEditKnownIssueTests {
  static let fields: [CustomField] = [
    CustomField(id: 1, name: "Float", dataType: .float),
    CustomField(id: 2, name: "Bool", dataType: .boolean),
    CustomField(id: 3, name: "Integer", dataType: .integer),
    CustomField(id: 4, name: "Monetary", dataType: .monetary),
    CustomField(id: 5, name: "Link", dataType: .documentLink),
    CustomField(id: 6, name: "Date", dataType: .date),
    CustomField(id: 7, name: "String A", dataType: .string),
    CustomField(id: 8, name: "String B", dataType: .string),
    CustomField(id: 9, name: "String C", dataType: .string),
  ]

  private let germany = Locale(identifier: "de_DE")

  private func entries(_ json: String) throws -> CustomFieldRawEntryList {
    try JSONDecoder().decode(CustomFieldRawEntryList.self, from: Data(json.utf8))
  }

  /// Opens the document editor and returns once it has loaded.
  private func openEditor(_ document: Box<ProtoDocument>) async throws -> ViewHost {
    let store = try await customFieldStore(Self.fields)
    let host = try await ViewHost(
      NavigationStack { CustomFieldsEditView(document: document.binding) }
        .environment(store)
        .environmentObject(ErrorController()))
    await host.settle(.seconds(1))
    return host
  }

  private func document(_ json: String) throws -> Box<ProtoDocument> {
    var document = ProtoDocument(title: "test")
    document.customFields = try entries(json)
    return Box(document)
  }

  private func instance(_ id: UInt, _ value: CustomFieldValue) throws -> Box<CustomFieldInstance> {
    let field = try #require(Self.fields.first { $0.id == id })
    return Box(CustomFieldInstance(field: field, value: value))
  }

  @Test("The editor shows the document's values and changes nothing")
  func control() async throws {
    let json = #"[{"field": 7, "value": "a"}, {"field": 8, "value": "b"}]"#
    let document = try document(json)
    let host = try await openEditor(document)
    #expect(host.textFields.map(\.text) == ["a", "b"])
    let before = try entries(json)
    #expect(document.value.customFields == before)
  }

  @Test(
    "Opening the editor does not change the document",
    arguments: [
      #"[{"field": 1, "value": 5}]"#,
      #"[{"field": 2, "value": null}]"#,
      #"[{"field": 4, "value": "1000"}]"#,
      #"[{"field": 7, "value": null}]"#,
      // Field 99 has no local definition.
      #"[{"field": 99, "value": "x"}, {"field": 7, "value": "a"}]"#,
    ])
  func openingChangesNothing(json: String) async throws {
    let document = try document(json)
    _ = try await openEditor(document)
    let before = try entries(json)
    #expect(document.value.customFields == before)
  }

  @Test("A linked document that can't be loaded stays linked")
  func unloadableLinkStays() async throws {
    let store = try await customFieldStore(Self.fields)
    for title in ["one", "two"] {
      try await store.repository.create(
        document: ProtoDocument(title: title), file: URL(string: "file:///a.pdf")!,
        filename: "a.pdf")
    }
    let ids = store.previewRepository(as: TransientRepository.self).allDocuments().map(\.id)
    try #require(ids.count == 2)
    let links = ids + [4711]

    let box = try instance(5, .documentLink(links))
    let host = try await ViewHost(
      NavigationStack { Form { DocumentLinkView(instance: box.binding, document: nil) } }
        .environment(store))
    await host.settle(.seconds(1))
    withKnownIssue {
      guard case .documentLink(let after) = box.value.value else {
        Issue.record("not a document link")
        return
      }
      #expect(Set(after) == Set(links))
    }
  }

  // The reads race, so one that happens to finish in order is not a fix.
  @Test("Opening a document link keeps the order of the links")
  func linkOrderStays() async throws {
    let store = try await customFieldStore(Self.fields)
    for title in ["one", "two", "three"] {
      try await store.repository.create(
        document: ProtoDocument(title: title), file: URL(string: "file:///a.pdf")!,
        filename: "a.pdf")
    }
    let ids = store.previewRepository(as: TransientRepository.self).allDocuments().map(\.id)
    let box = try instance(5, .documentLink(ids.reversed()))
    let host = try await ViewHost(
      NavigationStack { Form { DocumentLinkView(instance: box.binding, document: nil) } }
        .environment(store))
    await host.settle(.seconds(1))
    withKnownIssue(isIntermittent: true) {
      #expect(box.value.value == .documentLink(ids.reversed()))
    }
  }

  @Test("A decimal comma can be typed into a float field")
  func decimalComma() async throws {
    let box = try instance(1, .float(nil))
    let host = try await ViewHost(
      Form { FloatView(instance: box.binding) }.environment(\.locale, germany))
    await host.settle()
    await host.type("1,5", into: try #require(host.textFields.first))
    #expect(box.value.value == .float(1.5))
  }

  @Test("A float field accepts typed digits")
  func decimalControl() async throws {
    let box = try instance(1, .float(nil))
    let host = try await ViewHost(Form { FloatView(instance: box.binding) })
    await host.settle()
    await host.type("15", into: try #require(host.textFields.first))
    #expect(box.value.value == .float(15))
  }

  @Test("The date editor follows the value")
  func dateValue() async throws {
    let box = try instance(6, .date(nil))
    let host = try await ViewHost(Form { DateView(instance: box.binding) })
    await host.settle()
    #expect(host.all(UIDatePicker.self).isEmpty)
    box.value.value = .date(Date(timeIntervalSince1970: 0))
    await host.settle()
    #expect(host.all(UIDatePicker.self).count == 1)
    box.value.value = .date(nil)
    await host.settle()
    #expect(host.all(UIDatePicker.self).isEmpty)
  }

  @Test("A toggle writes the value")
  func toggleValue() async throws {
    let box = try instance(2, .boolean(false))
    let host = try await ViewHost(Form { BooleanView(instance: box.binding) })
    await host.settle()
    let toggle = try #require(host.all(UISwitch.self).first)
    toggle.setOn(true, animated: false)
    toggle.sendActions(for: .valueChanged)
    await host.settle()
    #expect(box.value.value == .boolean(true))
  }

  @Test("Text that isn't a number is rejected")
  func rejectedText() async throws {
    let box = try instance(1, .float(nil))
    let host = try await ViewHost(Form { FloatView(instance: box.binding) })
    await host.settle()
    let field = try #require(host.textFields.first)
    await host.type("1a2", into: field)
    #expect(field.text == "12")
    #expect(box.value.value == .float(12))
    await host.clear(field)
    #expect(field.text == "")
    #expect(box.value.value == .float(nil))
  }

  @Test("A number field follows the value")
  func externalChange() async throws {
    let box = try instance(1, .float(1.5))
    let host = try await ViewHost(Form { FloatView(instance: box.binding) })
    await host.settle()
    let field = try #require(host.textFields.first)
    await host.type("2", into: field)
    #expect(box.value.value == .float(1.52))
    box.value.value = .float(7)
    await host.settle()
    #expect(field.text == "7")
  }

  @Test("A currency is typed letter by letter and invalid until complete")
  func typedCurrency() async throws {
    let box = try instance(4, .monetary(currency: "EUR", amount: 1))
    let host = try await ViewHost(Form { MonetaryView(instance: box.binding) })
    await host.settle()
    let field = try #require(host.textFields.first { $0.text == "EUR" })
    await host.clear(field)
    await host.type("us", into: field)
    #expect(!box.value.isValid)
    await host.type("d1x", into: field)
    #expect(field.text == "USD")
    #expect(box.value.value == .monetary(currency: "USD", amount: 1))
  }

  // Neither pad has a minus key.
  @Test("Number fields can be given a negative value", arguments: [1, 3, 4] as [UInt])
  func minusKey(fieldID: UInt) async throws {
    let value: CustomFieldValue =
      switch fieldID {
      case 1: .float(nil)
      case 3: .integer(nil)
      default: .monetary(currency: "EUR", amount: nil)
      }
    let box = try instance(fieldID, value)
    let host = try await ViewHost(
      Form {
        switch fieldID {
        case 1: FloatView(instance: box.binding)
        case 3: IntegerView(instance: box.binding)
        default: MonetaryView(instance: box.binding)
        }
      })
    await host.settle()
    let field = try #require(host.textFields.last)
    #expect(![.numberPad, .decimalPad].contains(field.keyboardType))

    await host.type("-5", into: field)
    #expect(box.value.value.number == -5)
  }

  @Test("Clearing the currency and then typing an amount uses the default currency")
  func clearedCurrency() async throws {
    var field = try #require(Self.fields.first { $0.id == 4 })
    field.extraData.defaultCurrency = "CHF"
    let box = Box(
      CustomFieldInstance(field: field, value: .monetary(currency: "EUR", amount: 1)))
    let host = try await ViewHost(
      Form { MonetaryView(instance: box.binding) }.environment(
        \.locale, Locale(identifier: "en_US"))
    )
    await host.settle()
    let currency = try #require(host.textFields.first { $0.text == "EUR" })
    let amount = try #require(host.textFields.first { $0.text == "1" })
    await host.clear(currency)
    #expect(box.value.value == .monetary(currency: "CHF", amount: 1))
    await host.clear(amount)
    await host.type("5", into: amount)
    #expect(box.value.value == .monetary(currency: "CHF", amount: 5))
  }

  @Test("Deleting a field leaves the other fields showing their own value")
  func deleteKeepsRowIdentity() async throws {
    let document = try document(
      #"[{"field": 7, "value": "a"}, {"field": 8, "value": "b"}, {"field": 9, "value": "c"}]"#)
    try await withAccessibility {
      let host = try await openEditor(document)
      try host.delete(host.rows[0])
      await host.settle(.seconds(2))
      #expect(document.value.customFields.map(\.field) == [8, 9])
      #expect(host.textFields.map(\.text) == ["b", "c"])

      await host.type("x", into: try #require(host.textFields.first))
      #expect(document.value.customFields.map(\.value) == [.string("bx"), .string("c")])
    }
  }

  @Test("Deleting two fields quickly deletes those two")
  func quickDeletes() async throws {
    let document = try document(
      #"[{"field": 7, "value": "a"}, {"field": 8, "value": "b"}, {"field": 9, "value": "c"}]"#)
    try await withAccessibility {
      let host = try await openEditor(document)
      let rowB = host.rows[1]
      try host.delete(host.rows[0])
      await host.settle(.milliseconds(200))
      try host.delete(rowB)
      await host.settle(.seconds(2))
      #expect(document.value.customFields.map(\.field) == [9])
    }
  }
}
