//
//  FieldSelectionDraft.swift
//  AppShared
//

import Foundation

/// An ordered selection of field keys while it is edited. The caller decides
/// which keys can be picked and what the default is.
public struct FieldSelectionDraft: Equatable, Sendable {
  public let defaults: [String]

  /// The picked keys in display order. Can hold keys that are not available,
  /// such as a custom field that was deleted: they stay until hidden.
  public private(set) var shown: [String]

  /// - Parameter stored: `nil` for the default.
  public init(stored: [String]?, defaults: [String]) {
    self.defaults = defaults
    var seen = Set<String>()
    shown = (stored ?? defaults).filter { seen.insert($0).inserted }
  }

  /// What to store: `nil` while the selection is the default, so that it follows
  /// the default if that changes.
  public var stored: [String]? { isDefault ? nil : shown }

  public var isDefault: Bool { shown == defaults }

  /// The keys in `available` that are not shown, in that order.
  public func hidden(from available: [String]) -> [String] {
    let shown = Set(shown)
    return available.filter { !shown.contains($0) }
  }

  /// Shows `key` after the ones already shown.
  public mutating func show(_ key: String) {
    guard !shown.contains(key) else { return }
    shown.append(key)
  }

  public mutating func hide(_ key: String) {
    shown.removeAll { $0 == key }
  }

  /// Takes `List.onMove`'s arguments.
  public mutating func move(from source: IndexSet, to destination: Int) {
    let moved = source.map { shown[$0] }
    let insertion = destination - source.count { $0 < destination }
    for index in source.reversed() { shown.remove(at: index) }
    shown.insert(contentsOf: moved, at: insertion)
  }

  public mutating func reset() {
    shown = defaults
  }
}
