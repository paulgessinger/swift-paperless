//
//  CustomFieldDisplayValue.swift
//  AppShared
//

import DataModel
import Foundation

/// A custom field's value prepared for compact, read-only display.
public enum CustomFieldDisplayValue: Equatable, Sendable {
  /// The field is not attached to the document, or is null, empty text or an
  /// empty list of links. `false` and 0 are values.
  case unset
  /// A single line.
  case text(String)
  /// Text that may be long. Runs of whitespace, newlines included, are single
  /// spaces.
  case longText(String)
  case url(String)
  case boolean(Bool)
  case documentLinks([UInt])
  /// The value doesn't fit the field's definition, or the app doesn't know the
  /// field's type.
  case invalid
}

public struct CustomFieldFormatter: Sendable {
  private let locale: Locale
  private let dateFormatter: DateFormatter

  /// Follows the user's locale and formats dates like `DocumentCell` does.
  public static let current = CustomFieldFormatter(locale: .autoupdatingCurrent)

  public init(locale: Locale) {
    self.locale = locale
    dateFormatter = DateFormatter()
    dateFormatter.locale = locale
    dateFormatter.dateStyle = .short
    dateFormatter.timeStyle = .none
  }

  /// - Parameter rawValue: `nil` if the field is not attached to the document.
  public func display(
    _ field: CustomField, _ rawValue: CustomFieldRawValue?
  ) -> CustomFieldDisplayValue {
    // Before the conversion below, which reads null as a type's default: a null
    // boolean would come out as `false`.
    switch rawValue {
    case nil, .some(.none), .string(""), .idList([]): return .unset
    default: break
    }
    guard let rawValue else { return .unset }

    let value = CustomFieldInstance(field: field, rawValue: rawValue, locale: locale).value
    switch value {
    case .string(let string):
      return field.dataType == .longText
        ? .longText(string.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        : .text(string)
    case .boolean(let bool):
      return .boolean(bool)
    case .date(let date):
      return date.map { .text(dateFormatter.string(from: $0)) } ?? .unset
    case .select(let option):
      return option.map { .text($0.label) } ?? .unset
    case .documentLink(let ids):
      return .documentLinks(ids)
    case .url(let url):
      // The stored text: `URL` percent-encodes what the user typed.
      guard url != nil, case .string(let string) = rawValue else { return .unset }
      return .url(Self.withoutScheme(string))
    case .integer(let number):
      // Ungrouped: these are years and invoice numbers as often as quantities.
      return number.map { .text($0.formatted(.number.grouping(.never).locale(locale))) } ?? .unset
    case .float(let number):
      return number.map {
        .text(
          $0.formatted(
            .number.grouping(.never).precision(.significantDigits(1...15)).locale(locale)))
      } ?? .unset
    case .monetary(let currency, let amount):
      return amount.map { .text(format($0, currency: currency)) } ?? .unset
    case .invalid:
      return .invalid
    }
  }

  private func format(_ amount: Decimal, currency: String) -> String {
    currency.isEmpty
      ? amount.formatted(.number.precision(.fractionLength(2)).locale(locale))
      : amount.formatted(.currency(code: currency).locale(locale))
  }

  private static func withoutScheme(_ string: String) -> String {
    guard let scheme = string.range(of: "://") else { return string }
    let rest = string[scheme.upperBound...]
    return String(rest.hasSuffix("/") ? rest.dropLast() : rest)
  }
}
