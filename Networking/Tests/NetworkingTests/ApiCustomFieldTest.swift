//
//  ApiCustomFieldTest.swift
//  Networking
//

import Common
import DataModel
import Foundation
import Testing

@testable import Networking

private let decoder = makeDecoder(tz: .current)

@Suite("ApiCustomFieldTest")
struct ApiCustomFieldTest {
  @Test("Decode a select-type custom field")
  func testDecodingSelectField() throws {
    let json = """
      {
          "id": 10,
          "name": "Custom select",
          "data_type": "select",
          "extra_data": {
              "select_options": [
                  {
                      "label": "Option 1",
                      "id": "9whg6VME2kWnDy9w"
                  },
                  {
                      "label": "Option 2",
                      "id": "VJc5Rk1yKQI95sFH"
                  }
              ],
              "default_currency": null
          },
          "document_count": 1
      }
      """.data(using: .utf8)!

    let field = try decoder.decode(ApiCustomField.self, from: json).domain

    #expect(field.id == 10)
    #expect(field.name == "Custom select")
    #expect(field.dataType == .select)
    #expect(field.documentCount == 1)
    #expect(field.extraData.defaultCurrency == nil)
    #expect(field.extraData.selectOptions.count == 2)
    #expect(field.extraData.selectOptions[0].label == "Option 1")
    #expect(field.extraData.selectOptions[0].id == "9whg6VME2kWnDy9w")
    #expect(field.extraData.selectOptions[1].label == "Option 2")
    #expect(field.extraData.selectOptions[1].id == "VJc5Rk1yKQI95sFH")
  }

  @Test("Decode a monetary-type custom field")
  func testDecodingMonetaryField() throws {
    let json = """
      {
          "id": 5,
          "name": "Custom money USD explicit",
          "data_type": "monetary",
          "extra_data": {
              "select_options": [],
              "default_currency": "USD"
          },
          "document_count": 1
      }
      """.data(using: .utf8)!

    let field = try decoder.decode(ApiCustomField.self, from: json).domain

    #expect(field.id == 5)
    #expect(field.name == "Custom money USD explicit")
    #expect(field.dataType == .monetary)
    #expect(field.documentCount == 1)
    #expect(field.extraData.defaultCurrency == "USD")
    #expect(field.extraData.selectOptions.isEmpty)
  }

  @Test("Decode a custom field list")
  func testDecodingCustomFieldList() throws {
    let json = """
      {
          "count": 2,
          "next": null,
          "previous": null,
          "all": [10, 5],
          "results": [
              {
                  "id": 10,
                  "name": "Custom select",
                  "data_type": "select",
                  "extra_data": {
                      "select_options": [
                          {
                              "label": "Option 1",
                              "id": "9whg6VME2kWnDy9w"
                          }
                      ],
                      "default_currency": null
                  },
                  "document_count": 1
              },
              {
                  "id": 5,
                  "name": "Custom money USD explicit",
                  "data_type": "monetary",
                  "extra_data": {
                      "select_options": [],
                      "default_currency": "USD"
                  },
                  "document_count": 1
              }
          ]
      }
      """.data(using: .utf8)!

    let list = try decoder.decode(ListResponse<ApiCustomField>.self, from: json)
    let results = list.results.map(\.domain)

    #expect(list.count == 2)
    #expect(list.next == nil)
    #expect(list.previous == nil)
    #expect(results.count == 2)

    let selectField = results[0]
    #expect(selectField.id == 10)
    #expect(selectField.dataType == .select)
    #expect(selectField.extraData.selectOptions.count == 1)

    let monetaryField = results[1]
    #expect(monetaryField.id == 5)
    #expect(monetaryField.dataType == .monetary)
    #expect(monetaryField.extraData.defaultCurrency == "USD")
  }

  @Test(
    "Decode custom fields with each data type",
    arguments: [
      "string",
      "longtext",
      "url",
      "date",
      "boolean",
      "integer",
      "float",
      "monetary",
      "documentlink",
      "select",
    ]
  )
  func testDecodingFieldsWithAllDataTypes(typeStr: String) throws {
    let json = """
      {
          "id": 1,
          "name": "Test field",
          "data_type": "\(typeStr)",
          "extra_data": {
              "select_options": [],
              "default_currency": null
          },
          "document_count": 0
      }
      """.data(using: .utf8)!

    let field = try decoder.decode(ApiCustomField.self, from: json).domain
    #expect(field.dataType.rawValue == typeStr)
    #expect(field.dataType != .other(typeStr))
  }

  @Test("Decode unknown data type as .other(...)")
  func testDecodingUnknownDataType() throws {
    let json = """
      {
          "id": 1,
          "name": "Future field type",
          "data_type": "future_type",
          "extra_data": {
              "select_options": [],
              "default_currency": null
          },
          "document_count": 0
      }
      """.data(using: .utf8)!

    let field = try decoder.decode(ApiCustomField.self, from: json).domain
    #expect(field.dataType == .other("future_type"))
  }

  @Test("Decode tolerates null entries in select_options")
  func testDecodingStringFieldWithNullSelectOptions() throws {
    let json = """
      {
        "id": 3,
        "name": "Reference number",
        "data_type": "string",
        "extra_data": {
          "select_options": [
            null
          ],
          "default_currency": null
        },
        "document_count": 2
      }
      """.data(using: .utf8)!

    let field = try decoder.decode(ApiCustomField.self, from: json).domain

    #expect(field.id == 3)
    #expect(field.name == "Reference number")
    #expect(field.dataType == .string)
    #expect(field.documentCount == 2)
    #expect(field.extraData.defaultCurrency == nil)
    #expect(field.extraData.selectOptions.isEmpty)
    #expect(!field.extraData.hasUnreadableSelectOptions)
  }
  @Test(
    "Decode skips legacy string select options",
    .bug("https://github.com/paulgessinger/swift-paperless/issues/997", id: 997)
  )
  func testDecodingLegacyStringSelectOptions() throws {
    let json = """
      {
          "count": 2,
          "next": null,
          "previous": null,
          "all": [7, 10],
          "results": [
              {
                  "id": 7,
                  "name": "Legacy select",
                  "data_type": "select",
                  "extra_data": {
                      "select_options": ["Option A", "Option B"],
                      "default_currency": null
                  },
                  "document_count": 3
              },
              {
                  "id": 10,
                  "name": "Custom select",
                  "data_type": "select",
                  "extra_data": {
                      "select_options": [
                          "Stray",
                          {
                              "label": "Option 1",
                              "id": "9whg6VME2kWnDy9w"
                          }
                      ],
                      "default_currency": null
                  },
                  "document_count": 1
              }
          ]
      }
      """.data(using: .utf8)!

    let list = try decoder.decode(ListResponse<ApiCustomField>.self, from: json)
    let results = list.results.map(\.domain)

    #expect(results.count == 2)
    #expect(results[0].id == 7)
    #expect(results[0].dataType == .select)
    #expect(results[0].documentCount == 3)
    #expect(results[0].extraData.selectOptions.isEmpty)
    #expect(
      results[1].extraData.selectOptions == [
        CustomFieldSelectOption(id: "9whg6VME2kWnDy9w", label: "Option 1")
      ])
    #expect(results[0].extraData.hasUnreadableSelectOptions)
    #expect(results[1].extraData.hasUnreadableSelectOptions)
  }
}

@Suite("CustomFieldDataType raw values")
struct CustomFieldDataTypeRawTest {
  @Test("All data types round-trip raw values")
  func testDecodingAllDataTypes() throws {
    #expect(try #require(CustomFieldDataType(rawValue: "string")) == .string)
    #expect(try #require(CustomFieldDataType(rawValue: "longtext")) == .longText)
    #expect(try #require(CustomFieldDataType(rawValue: "url")) == .url)
    #expect(try #require(CustomFieldDataType(rawValue: "date")) == .date)
    #expect(try #require(CustomFieldDataType(rawValue: "boolean")) == .boolean)
    #expect(try #require(CustomFieldDataType(rawValue: "integer")) == .integer)
    #expect(try #require(CustomFieldDataType(rawValue: "float")) == .float)
    #expect(try #require(CustomFieldDataType(rawValue: "monetary")) == .monetary)
    #expect(try #require(CustomFieldDataType(rawValue: "documentlink")) == .documentLink)
    #expect(try #require(CustomFieldDataType(rawValue: "select")) == .select)
  }
}

@Suite("ApiCustomFieldWriteTest")
struct ApiCustomFieldWriteTest {
  private func json(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try #require(String(data: encoder.encode(value), encoding: .utf8))
  }

  private let select = CustomField(
    id: 1, name: "Status", dataType: .select,
    extraData: .init(selectOptions: [.init(id: "a", label: "Open")]))

  private func monetary(_ currency: String?) -> CustomField {
    CustomField(
      id: 2, name: "Total", dataType: .monetary, extraData: .init(defaultCurrency: currency))
  }

  @Test("Create leaves out extra data for types that have none")
  func createString() throws {
    let body = try json(ApiCustomFieldCreate(from: .init(name: "Note", dataType: .longText)))
    #expect(body == #"{"data_type":"longtext","name":"Note"}"#)
  }

  @Test("Create sends new select options without an id")
  func createSelect() throws {
    let body = try json(
      ApiCustomFieldCreate(
        from: .init(
          name: "Status", dataType: .select,
          extraData: .init(selectOptions: [.init(id: "", label: "Open")]))))
    #expect(
      body
        == #"{"data_type":"select","extra_data":{"select_options":[{"label":"Open"}]},"name":"Status"}"#
    )
  }

  @Test(
    "Create sends only the currency for a monetary field, null for none",
    arguments: [("EUR", #""EUR""#), ("", "null"), (nil, "null")] as [(String?, String)])
  func createMonetary(currency: String?, encoded: String) throws {
    let body = try json(
      ApiCustomFieldCreate(
        from: .init(
          name: "Total", dataType: .monetary,
          extraData: .init(
            selectOptions: [.init(id: "", label: "left over")], defaultCurrency: currency))))
    #expect(
      body
        == #"{"data_type":"monetary","extra_data":{"default_currency":\#(encoded)},"name":"Total"}"#
    )
  }

  @Test("Renaming a select field still sends its options")
  func renameSelect() throws {
    var edited = select
    edited.name = "State"
    let body = try json(ApiCustomFieldUpdate(from: edited))
    #expect(
      body
        == #"{"extra_data":{"select_options":[{"id":"a","label":"Open"}]},"name":"State"}"#)
  }

  @Test("Added options go without an id next to those that keep theirs")
  func addOption() throws {
    var edited = select
    edited.extraData.selectOptions.append(.init(id: "", label: "Done"))
    let body = try json(ApiCustomFieldUpdate(from: edited))
    #expect(
      body
        == #"{"extra_data":{"select_options":[{"id":"a","label":"Open"},{"label":"Done"}]},"name":"Status"}"#
    )
  }

  @Test(
    "Updating a monetary field sends its currency, null for none",
    arguments: [("EUR", #""EUR""#), ("", "null"), (nil, "null")] as [(String?, String)])
  func updateMonetary(currency: String?, encoded: String) throws {
    #expect(
      try json(ApiCustomFieldUpdate(from: monetary(currency)))
        == #"{"extra_data":{"default_currency":\#(encoded)},"name":"Total"}"#)
  }

  @Test("Updating leaves out extra data for types that have none")
  func updateString() throws {
    let field = CustomField(id: 3, name: "Note", dataType: .string)
    #expect(try json(ApiCustomFieldUpdate(from: field)) == #"{"name":"Note"}"#)
  }

  @Test("Editing needs 2.15 and API 7, long text 2.19")
  func features() {
    #expect(!BackendFeature.customFieldEditing.isSupported(on: Version(2, 14, 7), api: 7))
    #expect(!BackendFeature.customFieldEditing.isSupported(on: Version(2, 15, 0), api: 6))
    #expect(BackendFeature.customFieldEditing.isSupported(on: Version(2, 15, 0), api: 7))
    #expect(!BackendFeature.customFieldLongText.isSupported(on: Version(2, 18, 4), api: 9))
    #expect(BackendFeature.customFieldLongText.isSupported(on: Version(2, 19, 0), api: 9))
  }

  @Test("The repository refuses to write when the backend is too old or unknown")
  @MainActor
  func refusesOldBackend() async throws {
    for version in [Version(2, 14, 7), nil] {
      let repository = ApiRepository(
        connection: Connection(
          url: URL(string: "https://example.com")!, token: "t", identityName: nil,
          serverID: UUID()),
        mode: .release, contentStore: nil, urlSession: MockURLProtocol.makeSession(), apiVersion: 7,
        backendVersion: version)
      await #expect(throws: RequestError.unsupportedVersion(sentVersion: 7)) {
        try await repository.create(customField: .init(name: "Note"))
      }
      await #expect(throws: RequestError.unsupportedVersion(sentVersion: 7)) {
        try await repository.update(customField: select)
      }
      await #expect(throws: RequestError.unsupportedVersion(sentVersion: 7)) {
        try await repository.delete(customField: select)
      }
    }
  }
}
