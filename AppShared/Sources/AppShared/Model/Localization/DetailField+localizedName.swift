//
//  DetailField+localizedName.swift
//  AppShared
//

import DataModel
import Foundation

extension DetailField {
  public func localizedName(customFields: [UInt: CustomField]) -> String {
    switch self {
    case .field(let field): field.localizedName(customFields: customFields)
    case .customFieldsButton: String(localized: .customFields(.title))
    }
  }

  public func systemImage(customFields: [UInt: CustomField]) -> String {
    switch self {
    case .field(let field): field.systemImage(customFields: customFields)
    case .customFieldsButton: "list.bullet.rectangle.fill"
    }
  }
}
