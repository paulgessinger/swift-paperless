//
//  CustomFieldModel.swift
//  DataModel
//
//  Created by AI Assistant on 26.03.2024.
//

import Foundation

public enum CustomFieldDataType: RawRepresentable, Codable, Equatable, Hashable, Sendable {
  case string
  case url
  case date
  case boolean
  case integer
  case float
  case monetary
  case documentLink
  case select
  case other(String)

  // Added in https://github.com/paperless-ngx/paperless-ngx/pull/10846 v2.19.0
  case longText

  public init?(rawValue: String) {
    self =
      switch rawValue {
      case "string": .string
      case "longtext": .longText
      case "url": .url
      case "date": .date
      case "boolean": .boolean
      case "integer": .integer
      case "float": .float
      case "monetary": .monetary
      case "documentlink": .documentLink
      case "select": .select
      default: .other(rawValue)
      }
  }

  public var rawValue: String {
    switch self {
    case .string: "string"
    case .longText: "longtext"
    case .url: "url"
    case .date: "date"
    case .boolean: "boolean"
    case .integer: "integer"
    case .float: "float"
    case .monetary: "monetary"
    case .documentLink: "documentlink"
    case .select: "select"
    case .other(let value): value
    }
  }

  public static func == (lhs: CustomFieldDataType, rhs: CustomFieldDataType) -> Bool {
    switch (lhs, rhs) {
    case (.string, .string),
      (.longText, .longText),
      (.url, .url),
      (.date, .date),
      (.boolean, .boolean),
      (.integer, .integer),
      (.float, .float),
      (.monetary, .monetary),
      (.documentLink, .documentLink),
      (.select, .select):
      return true
    case (.other(let lValue), .other(let rValue)):
      return lValue == rValue
    default:
      return false
    }
  }
}

// Wire-symmetric leaf value type — round-tripped by ApiCustomFieldExtraData
// and the (future) storage layer. Stays Codable: wire, storage and domain
// shapes coincide here.
public struct CustomFieldSelectOption: Codable, Identifiable, Hashable, Sendable {
  /// Assigned by the server, and empty for an option it doesn't know yet.
  public var id: String
  public var label: String

  public init(id: String, label: String) {
    self.id = id
    self.label = label
  }
}

public struct CustomFieldExtraData: Sendable, Hashable {
  public var selectOptions: [CustomFieldSelectOption]
  public var defaultCurrency: String?
  /// The server's `select_options` also held entries that aren't options with an
  /// id, such as plain strings from before Paperless-ngx 2.13. `selectOptions`
  /// leaves them out.
  public var hasUnreadableSelectOptions: Bool

  public init(
    selectOptions: [CustomFieldSelectOption] = [],
    defaultCurrency: String? = nil,
    hasUnreadableSelectOptions: Bool = false
  ) {
    self.selectOptions = selectOptions
    self.defaultCurrency = defaultCurrency
    self.hasUnreadableSelectOptions = hasUnreadableSelectOptions
  }
}

public protocol CustomFieldProtocol: Sendable {
  var name: String { get set }
  var dataType: CustomFieldDataType { get }
  var extraData: CustomFieldExtraData { get set }
}

extension CustomFieldProtocol {
  public static var maximumNameLength: Int { 128 }

  /// Whether the app can save the definition. Saving a select field sends all of
  /// its options, so it would delete the ones the app couldn't read.
  public var isEditable: Bool {
    !(dataType == .select && extraData.hasUnreadableSelectOptions)
  }

  /// Whether the server accepts the definition, apart from the name having to be
  /// unique. The server skips the currency check on updates, so this is the only
  /// one there.
  public var isValid: Bool {
    guard !name.trimmingCharacters(in: .whitespaces).isEmpty,
      // The server counts code points.
      name.unicodeScalars.count <= Self.maximumNameLength
    else { return false }

    switch dataType {
    case .select:
      return !extraData.selectOptions.isEmpty
        && extraData.selectOptions.allSatisfy {
          !$0.label.trimmingCharacters(in: .whitespaces).isEmpty
        }
    case .monetary:
      guard let currency = extraData.defaultCurrency, !currency.isEmpty else { return true }
      return currency.wholeMatch(of: /[A-Z]{3}/) != nil
    default:
      return true
    }
  }
}

public struct CustomField: CustomFieldProtocol, Identifiable, Model, Hashable, Named, Sendable {
  public typealias SelectOption = CustomFieldSelectOption
  public typealias ExtraData = CustomFieldExtraData
  public typealias DataType = CustomFieldDataType

  public var id: UInt
  public var name: String
  public var dataType: DataType
  public var extraData: ExtraData
  public var documentCount: UInt?

  public init(
    id: UInt,
    name: String,
    dataType: DataType,
    extraData: ExtraData = ExtraData(),
    documentCount: UInt? = nil
  ) {
    self.id = id
    self.name = name
    self.dataType = dataType
    self.extraData = extraData
    self.documentCount = documentCount
  }
}

public struct ProtoCustomField: CustomFieldProtocol, Hashable {
  public var name: String
  public var dataType: CustomFieldDataType
  public var extraData: CustomFieldExtraData

  public init(
    name: String = "",
    dataType: CustomFieldDataType = .string,
    extraData: CustomFieldExtraData = CustomFieldExtraData()
  ) {
    self.name = name
    self.dataType = dataType
    self.extraData = extraData
  }
}
