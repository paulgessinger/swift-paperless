//
//  DocumentField+localizedName.swift
//  AppShared
//

import DataModel
import Foundation

extension DocumentField {
  public func localizedName(customFields: [UInt: CustomField]) -> String {
    switch self {
    case .title: String(localized: .app(.title))
    case .created: String(localized: .app(.documentEditCreatedDateLabel))
    case .added: String(localized: .documentMetadata(.addedDate))
    case .tags: String(localized: .app(.tags))
    case .correspondent: String(localized: .app(.correspondent))
    case .documentType: String(localized: .app(.documentType))
    case .storagePath: String(localized: .app(.storagePath))
    case .notes: String(localized: .documentMetadata(.notes))
    case .owner: String(localized: .app(.sortOrderOwner))
    case .shared: String(localized: .app(.fieldShared))
    case .asn: String(localized: .app(.asn))
    case .pageCount: String(localized: .app(.sortOrderPageCount))
    case .customField(let id):
      customFields[id]?.name ?? String(localized: .customFields(.unknownCustomField(id)))
    case .other(let key): key
    }
  }
}

extension DocumentField {
  public func systemImage(customFields: [UInt: CustomField]) -> String {
    switch self {
    case .title: "textformat"
    case .created: "calendar"
    case .added: "calendar.badge.plus"
    case .tags: "tag.fill"
    case .correspondent: "person.fill"
    case .documentType: "doc.fill"
    case .storagePath: "archivebox.fill"
    case .notes: "note.text"
    case .owner: "person.badge.key.fill"
    case .shared: "person.2.fill"
    case .asn: "qrcode"
    case .pageCount: "book.pages"
    case .customField(let id): customFields[id]?.dataType.systemImage ?? "questionmark"
    case .other: "questionmark"
    }
  }
}

extension CustomField.DataType {
  public var systemImage: String {
    switch self {
    case .string: "textformat"
    case .longText: "text.alignleft"
    case .url: "link"
    case .date: "calendar"
    case .boolean: "checkmark.square"
    case .integer, .float: "number"
    case .monetary: "banknote"
    case .documentLink: "doc.on.doc"
    case .select: "list.bullet"
    case .other: "questionmark"
    }
  }
}
