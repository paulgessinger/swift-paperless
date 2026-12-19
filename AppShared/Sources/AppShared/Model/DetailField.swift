//
//  DetailField.swift
//  AppShared
//

import DataModel
import Foundation

/// A field of a document in the detail view. ``DetailLayout`` says which of them
/// can be hidden and moved.
public enum DetailField: RawRepresentable, Hashable, Identifiable, Sendable {
  case field(DocumentField)
  /// The button that opens all of the document's custom fields. Only the detail
  /// view has it, so its key is none of paperless-ngx's.
  case customFieldsButton

  private static let customFieldsButtonKey = "app:custom_fields"

  public init(rawValue: String) {
    self =
      rawValue == Self.customFieldsButtonKey
      ? .customFieldsButton : .field(DocumentField(rawValue: rawValue))
  }

  public var rawValue: String {
    switch self {
    case .field(let field): field.rawValue
    case .customFieldsButton: Self.customFieldsButtonKey
    }
  }

  public var id: Self { self }

  /// Whether the detail view has an editor for the field. Notes have a screen of
  /// their own instead.
  public var isEditable: Bool {
    switch self {
    case .field(.title), .field(.asn), .field(.correspondent), .field(.documentType),
      .field(.created), .field(.storagePath), .field(.owner), .field(.tags),
      .field(.customField), .customFieldsButton:
      true
    case .field(.added), .field(.pageCount), .field(.notes), .field(.other): false
    }
  }

  /// The field a deep link names.
  public init(_ target: Route.Action.EditTarget.Field) {
    self =
      switch target {
      case .title: .field(.title)
      case .tags: .field(.tags)
      case .asn: .field(.asn)
      case .correspondent: .field(.correspondent)
      case .documentType: .field(.documentType)
      case .date: .field(.created)
      case .storagePath: .field(.storagePath)
      case .owner: .field(.owner)
      case .customFields: .customFieldsButton
      case .notes: .field(.notes)
      }
  }
}

/// Which fields the detail view shows, and in which rows.
public enum DetailLayout {
  public static let defaults: [DetailField] = [
    .field(.asn), .field(.correspondent), .field(.documentType), .field(.created),
    .field(.storagePath), .field(.owner), .customFieldsButton, .field(.tags),
  ]

  /// Built-in fields that can be picked but aren't shown by default.
  public static let extras: [DetailField] = [
    .field(.added), .field(.pageCount), .field(.notes),
  ]

  /// The fields that can be picked: the built-in ones, then the custom fields by
  /// name.
  public static func available(
    customFields: [UInt: CustomField], canViewCustomFields: Bool
  ) -> [DetailField] {
    let builtIn = defaults + extras
    guard canViewCustomFields else { return builtIn }
    return builtIn
      + customFields.values
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      .map { .field(.customField($0.id)) }
  }

  /// The fields of `selection` that can be shown now. One that can't, such as a
  /// custom field whose definition isn't cached, is skipped but stays selected.
  public static func visible(
    selection: [String]?, customFields: [UInt: CustomField], canViewCustomFields: Bool
  ) -> [DetailField] {
    guard let selection else { return defaults }
    var seen = Set<DetailField>()
    return selection.map(DetailField.init(rawValue:)).filter { field in
      let canShow =
        if case .field(.customField(let id)) = field {
          // The cache keeps definitions after the permission is revoked.
          canViewCustomFields && customFields[id] != nil
        } else {
          defaults.contains(field) || extras.contains(field)
        }
      return canShow && seen.insert(field).inserted
    }
  }

  /// Those of `fields` that can be set while documents are created, in the same
  /// order. Tags are added if there are any, since they are uploaded whether
  /// they show or not.
  /// - Parameters:
  ///   - documents: how many documents share the fields. An archive serial
  ///     number belongs to one.
  ///   - supportsCustomFields: whether the server takes custom fields with an
  ///     upload.
  public static func creation(
    _ fields: [DetailField], documents: Int, supportsCustomFields: Bool, hasTags: Bool
  ) -> [DetailField] {
    let result = fields.filter { field in
      switch field {
      case .field(.correspondent), .field(.documentType), .field(.created),
        .field(.storagePath), .field(.tags):
        true
      case .field(.asn): documents == 1
      case .field(.customField), .customFieldsButton: supportsCustomFields
      case .field: false
      }
    }
    return hasTags && !result.contains(.field(.tags)) ? result + [.field(.tags)] : result
  }

  /// Whether a field takes a full row. Decided by its type, not its value, so
  /// that fields keep their place from one document to the next.
  public static func isWide(_ field: DetailField, customFields: [UInt: CustomField]) -> Bool {
    switch field {
    case .field(.tags): true
    case .field(.customField(let id)):
      switch customFields[id]?.dataType {
      case .longText, .url, .documentLink: true
      default: false
      }
    default: false
    }
  }

  /// `fields` in rows of up to `columns`, in order. A wide field has a row to
  /// itself, which can leave the row before it short.
  public static func rows(
    _ fields: [DetailField], columns: Int, isWide: (DetailField) -> Bool
  ) -> [[DetailField]] {
    var rows: [[DetailField]] = []
    var isOpen = false
    for field in fields {
      let wide = isWide(field)
      if !wide, isOpen, rows[rows.count - 1].count < columns {
        rows[rows.count - 1].append(field)
      } else {
        rows.append([field])
      }
      isOpen = !wide
    }
    return rows
  }
}
