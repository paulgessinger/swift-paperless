//
//  OfflineBrowsingMode+localizedName.swift
//  swift-paperless
//

import DataModel
import Foundation

extension OfflineBrowsingMode {
  public var localizedName: String {
    switch self {
    case .recentlyBrowsed:
      String(localized: .settings(.offlineBrowsingModeRecentlyBrowsed))
    case .libraryText:
      String(localized: .settings(.offlineBrowsingModeLibraryText))
    case .entireLibrary:
      String(localized: .settings(.offlineBrowsingModeEntireLibrary))
    }
  }
}
