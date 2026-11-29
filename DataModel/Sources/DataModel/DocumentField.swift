import Foundation

/// A document property that can be picked for display. Raw values are the keys
/// paperless-ngx uses in a saved view's `display_fields`.
public enum DocumentField: RawRepresentable, Hashable, Sendable {
  case title
  case created
  case added
  case tags
  case correspondent
  case documentType
  case storagePath
  case notes
  case owner
  case shared
  case asn
  case pageCount
  case customField(UInt)
  /// A key this version doesn't know, kept so that storing it again loses nothing.
  case other(String)

  private static let customFieldPrefix = "custom_field_"

  public init(rawValue: String) {
    self =
      switch rawValue {
      case "title": .title
      case "created": .created
      case "added": .added
      case "tag": .tags
      case "correspondent": .correspondent
      case "documenttype": .documentType
      case "storagepath": .storagePath
      case "note": .notes
      case "owner": .owner
      case "shared": .shared
      case "asn": .asn
      case "pagecount": .pageCount
      default: Self.customField(key: rawValue) ?? .other(rawValue)
      }
  }

  private static func customField(key: String) -> DocumentField? {
    guard key.hasPrefix(customFieldPrefix) else { return nil }
    let digits = key.dropFirst(customFieldPrefix.count)
    // Only the canonical spelling, so that the key round-trips.
    guard let id = UInt(digits), String(id) == digits else { return nil }
    return .customField(id)
  }

  public var rawValue: String {
    switch self {
    case .title: "title"
    case .created: "created"
    case .added: "added"
    case .tags: "tag"
    case .correspondent: "correspondent"
    case .documentType: "documenttype"
    case .storagePath: "storagepath"
    case .notes: "note"
    case .owner: "owner"
    case .shared: "shared"
    case .asn: "asn"
    case .pageCount: "pagecount"
    case .customField(let id): "\(Self.customFieldPrefix)\(id)"
    case .other(let key): key
    }
  }
}
