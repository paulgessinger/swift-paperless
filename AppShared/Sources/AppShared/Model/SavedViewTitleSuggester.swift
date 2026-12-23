//
//  SavedViewTitleSuggester.swift
//  AppShared
//

import DataModel
import Foundation

/// Suggests a title for a new saved view from the filter it is created from.
public struct SavedViewTitleSuggester {
  var documentTypes: [UInt: DocumentType] = [:]
  var correspondents: [UInt: Correspondent] = [:]
  var tags: [UInt: Tag] = [:]
  var storagePaths: [UInt: StoragePath] = [:]
  var customFields: [UInt: CustomField] = [:]
  var users: [UInt: User] = [:]
  var currentUserID: UInt?
  var savedViews: [UInt: SavedView] = [:]

  private static let maxParts = 3
  private static let maxNamesPerPart = 2
  /// The server rejects longer saved view names.
  private static let maxLength = 128

  /// Up to three parts describing `filter`, most specific first. A filter
  /// derived from a saved view gives that view's name and what was added to it.
  ///
  /// More parts are used only to avoid the name of an existing view. Empty if
  /// that isn't possible, or if nothing in the filter can be named.
  public func title(for filter: FilterState) -> String {
    let savedView = filter.savedView.flatMap { savedViews[$0] }
    let base = savedView.map(FilterState.init(savedView:)) ?? .default

    let prefix = savedView.map { [$0.name] } ?? []
    let specific = specificParts(of: filter, addedTo: base)
    let general =
      Self.differOnlyInSorting(filter, base)
      ? [sortingPart(of: filter)] : generalParts(of: filter, addedTo: base)

    let parts = specific + general
    let preferred = specific.isEmpty ? general.count : specific.count
    let existing = Set(savedViews.values.map(\.name))

    for count in min(preferred, Self.maxParts - prefix.count)...parts.count {
      let title = String(
        (prefix + parts.prefix(count)).joined(separator: " · ").prefix(Self.maxLength))
      if !existing.contains(title) {
        return title
      }
    }
    return ""
  }

  // MARK: Parts

  private func specificParts(of filter: FilterState, addedTo base: FilterState) -> [String] {
    var parts = [
      names(filter.documentType.included, notIn: base.documentType.included) {
        documentTypes[$0]?.name
      },
      names(filter.correspondent.included, notIn: base.correspondent.included) {
        correspondents[$0]?.name
      },
      names(filter.tags.included, notIn: base.tags.included) { tags[$0]?.name },
    ]

    if filter.date.created != base.date.created {
      parts.append(Self.label(for: filter.date.created))
    }
    if filter.date.added != base.date.added {
      parts.append(
        Self.labeled(.app(.dateFilterAdded), Self.label(for: filter.date.added)))
    }
    if filter.date.modified != base.date.modified {
      parts.append(
        Self.labeled(.app(.dateFilterModified), Self.label(for: filter.date.modified)))
    }

    let searchText = filter.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !searchText.isEmpty, filter.searchText != base.searchText {
      parts.append("\"\(searchText)\"")
    }

    return parts.compactMap(\.self)
  }

  private func generalParts(of filter: FilterState, addedTo base: FilterState) -> [String] {
    var parts = [
      Self.labeled(
        .app(.documentTypeExclude),
        names(filter.documentType.excluded, notIn: base.documentType.excluded) {
          documentTypes[$0]?.name
        }),
      Self.labeled(
        .app(.correspondentExclude),
        names(filter.correspondent.excluded, notIn: base.correspondent.excluded) {
          correspondents[$0]?.name
        }),
      Self.labeled(
        .app(.tagExclude),
        names(filter.tags.excluded, notIn: base.tags.excluded) { tags[$0]?.name }),
    ]

    if filter.documentType == .notAssigned, base.documentType != .notAssigned {
      parts.append(
        Self.labeled(
          .app(.documentType), String(localized: .app(.documentTypeNotAssignedPicker))))
    }
    if filter.correspondent == .notAssigned, base.correspondent != .notAssigned {
      parts.append(
        Self.labeled(
          .app(.correspondent), String(localized: .app(.correspondentNotAssignedPicker))))
    }
    if filter.tags == .notAssigned, base.tags != .notAssigned {
      parts.append(
        Self.labeled(.app(.tags), String(localized: .app(.tagsNotAssignedPicker))))
    }

    if filter.owner != base.owner {
      parts.append(ownerPart(filter.owner))
    }

    parts.append(
      names(filter.storagePath.included, notIn: base.storagePath.included) {
        storagePaths[$0]?.name
      })
    parts.append(
      Self.labeled(
        .app(.storagePathExclude),
        names(filter.storagePath.excluded, notIn: base.storagePath.excluded) {
          storagePaths[$0]?.name
        }))
    if filter.storagePath == .notAssigned, base.storagePath != .notAssigned {
      parts.append(
        Self.labeled(
          .app(.storagePath), String(localized: .app(.storagePathNotAssignedPicker))))
    }

    if filter.asn != base.asn {
      parts.append(Self.label(for: filter.asn))
    }

    if filter.duplicates != base.duplicates {
      switch filter.duplicates {
      case .any: break
      case .with: parts.append(String(localized: .app(.filterWithDuplicates)))
      case .without: parts.append(String(localized: .app(.filterWithoutDuplicates)))
      }
    }

    if filter.customField != base.customField {
      parts.append(names(filter.customField.fieldIDs) { customFields[$0]?.name })
    }

    return parts.compactMap(\.self)
  }

  private func ownerPart(_ owner: FilterState.Filter) -> String? {
    switch owner {
    case .any: nil
    case .notAssigned: String(localized: .app(.ownerUnowned))
    case .anyOf(let ids) where ids == [currentUserID]:
      String(localized: .app(.ownerMyDocuments))
    case .noneOf(let ids) where ids == [currentUserID]:
      String(localized: .app(.ownerSharedWithMe))
    case .anyOf(let ids):
      Self.labeled(.app(.sortOrderOwner), names(ids) { users[$0]?.username })
    case .noneOf: nil
    }
  }

  private func sortingPart(of filter: FilterState) -> String {
    let arrow = filter.sortOrder == .ascending ? "↑" : "↓"
    return "\(filter.sortField.localizedName(customFields: customFields)) \(arrow)"
  }

  // MARK: Helpers

  /// Compares the rules, which are what a saved view stores besides its sorting.
  private static func differOnlyInSorting(_ filter: FilterState, _ base: FilterState) -> Bool {
    let filter = filter.resolved
    let base = base.resolved
    return filter.sorting != base.sorting
      && filter.rules(for: .tantivy) == base.rules(for: .tantivy)
  }

  /// The first names of `ids` and how many more there are, e.g.
  /// "Telekom, Vodafone +1". `nil` if none of them has a known name.
  private func names(
    _ ids: [UInt], notIn baseIDs: [UInt] = [], name: (UInt) -> String?
  ) -> String? {
    let ids = ids.filter { !baseIDs.contains($0) }
    let shown = ids.compactMap(name).prefix(Self.maxNamesPerPart)
    guard !shown.isEmpty else { return nil }
    let list = shown.joined(separator: ", ")
    return ids.count > shown.count ? "\(list) +\(ids.count - shown.count)" : list
  }

  private static func labeled(_ label: LocalizedStringResource, _ value: String?) -> String? {
    value.map { "\(String(localized: label)): \($0)" }
  }

  private static func label(for date: FilterState.DateFilter.Argument) -> String? {
    func format(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }

    return switch date {
    case .any, .between(nil, nil): nil
    case .range(let range): range.localizedLabel
    case .between(let start?, nil): "≥ \(format(start))"
    case .between(nil, let end?): "≤ \(format(end))"
    case .between(let start?, let end?): "\(format(start)) – \(format(end))"
    }
  }

  private static func label(for asn: FilterState.AsnFilter) -> String? {
    let name = String(localized: .app(.asn))
    return switch asn {
    case .any: nil
    case .isNull: labeled(.app(.asn), String(localized: .app(.asnFilterIsNull)))
    case .isNotNull: labeled(.app(.asn), String(localized: .app(.asnFilterIsNotNull)))
    case .equalTo(let value): "\(name) = \(value)"
    case .greaterThan(let value): "\(name) > \(value)"
    case .lessThan(let value): "\(name) < \(value)"
    }
  }
}

extension SavedViewTitleSuggester {
  @MainActor
  public init(store: DocumentStore) {
    self.init(
      documentTypes: store.documentTypes,
      correspondents: store.correspondents,
      tags: store.tags,
      storagePaths: store.storagePaths,
      customFields: store.customFields,
      users: store.users,
      currentUserID: store.currentUser?.id,
      savedViews: store.savedViews)
  }
}

extension FilterState.Filter {
  fileprivate var included: [UInt] {
    if case .anyOf(let ids) = self { ids } else { [] }
  }

  fileprivate var excluded: [UInt] {
    if case .noneOf(let ids) = self { ids } else { [] }
  }
}

extension FilterState.TagFilter {
  fileprivate var included: [UInt] {
    switch self {
    case .any, .notAssigned: []
    case .allOf(let include, _): include
    case .anyOf(let ids): ids
    }
  }

  fileprivate var excluded: [UInt] {
    if case .allOf(_, let exclude) = self { exclude } else { [] }
  }
}

extension CustomFieldQuery {
  /// The fields the query refers to, each once, in the order they appear.
  fileprivate var fieldIDs: [UInt] {
    switch self {
    case .any: []
    case .expr(let expr): [expr.id]
    case .op(let op):
      op.args.flatMap(\.fieldIDs).reduce(into: []) { ids, id in
        if !ids.contains(id) { ids.append(id) }
      }
    }
  }
}
