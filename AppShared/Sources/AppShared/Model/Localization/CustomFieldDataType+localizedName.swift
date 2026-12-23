import DataModel

extension CustomFieldDataType {
  public var localizedName: String {
    switch self {
    case .string: String(localized: .customFields(.typeString))
    case .longText: String(localized: .customFields(.typeLongText))
    case .url: String(localized: .customFields(.typeUrl))
    case .date: String(localized: .customFields(.typeDate))
    case .boolean: String(localized: .customFields(.typeBoolean))
    case .integer: String(localized: .customFields(.typeInteger))
    case .float: String(localized: .customFields(.typeFloat))
    case .monetary: String(localized: .customFields(.typeMonetary))
    case .documentLink: String(localized: .customFields(.typeDocumentLink))
    case .select: String(localized: .customFields(.typeSelect))
    case .other(let value): value
    }
  }
}
