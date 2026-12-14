//
//  LinkedDocuments.swift
//  AppShared
//

import Foundation

/// How a document link field lists its documents, given the titles that are
/// cached.
public struct LinkedDocuments: Equatable, Sendable {
  /// The known titles, in the order of the links.
  public let titles: [String]
  /// How many links have no known title.
  public let missing: Int

  public init(ids: [UInt], titles: [UInt: String]) {
    self.titles = ids.compactMap { titles[$0] }
    missing = ids.count - self.titles.count
  }

  /// One line per known title, and one that counts the others.
  public var lines: [String] {
    if titles.isEmpty {
      [String(localized: .customFields(.linkedDocuments(missing)))]
    } else if missing > 0 {
      titles + [String(localized: .customFields(.linkedDocumentsMore(missing)))]
    } else {
      titles
    }
  }
}
