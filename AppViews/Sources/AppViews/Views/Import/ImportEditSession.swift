//
//  ImportEditSession.swift
//  AppViews
//

import AppShared
import Foundation
import Observation
import Persistence

/// The drafts one sheet edits, one at a time: which is on screen, which were
/// saved, and what closing does with the rest.
@MainActor
@Observable
public final class ImportEditSession: Identifiable {
  public nonisolated let id = UUID()

  @ObservationIgnored public let queue: ImportQueue
  public let editors: [ImportDraftEditor]
  public private(set) var index = 0
  public private(set) var saved: Set<UUID> = []
  /// Whether the drafts were made for this session. Closing asks what to do
  /// with new drafts; drafts that existed before simply stay.
  public let isNew: Bool

  public init(
    queue: ImportQueue, store: DocumentStore, drafts: [PendingImport], isNew: Bool = true
  ) {
    precondition(!drafts.isEmpty)
    self.queue = queue
    self.isNew = isNew
    editors = drafts.map { ImportDraftEditor(store: store, imports: queue.store, pending: $0) }
  }

  public var current: ImportDraftEditor { editors[index] }
  public var count: Int { editors.count }

  public var unsaved: [UUID] {
    editors.map(\.id).filter { !saved.contains($0) }
  }

  /// The nearest unsaved draft in `direction`, which is 1 or -1.
  private func neighbour(_ direction: Int) -> Int? {
    var candidate = index + direction
    while editors.indices.contains(candidate) {
      if !saved.contains(editors[candidate].id) { return candidate }
      candidate += direction
    }
    return nil
  }

  public var canGoBack: Bool { neighbour(-1) != nil }
  public var canGoForward: Bool { neighbour(1) != nil }

  public func go(_ direction: Int) {
    if let target = neighbour(direction) { index = target }
  }

  /// Saves the draft on screen for upload and moves to the next unsaved one,
  /// looking ahead first.
  /// - Returns: whether every draft is saved now.
  @discardableResult
  public func saveCurrent() async throws -> Bool {
    let id = current.id
    try await queue.save([id])
    saved.insert(id)
    if let next = neighbour(1) ?? neighbour(-1) {
      index = next
      return false
    }
    return true
  }

  /// The imports as drafts, taking those that are queued, failed or rejected
  /// back to drafts first. Ids that no longer exist are left out.
  public static func drafts(_ ids: [UUID], queue: ImportQueue) async throws -> [PendingImport] {
    var drafts: [PendingImport] = []
    for id in ids {
      guard let pending = try await queue.store.database.pendingImport(id: id) else { continue }
      if pending.record.state == .draft {
        drafts.append(pending)
      } else {
        try await queue.store.edit(id)
        if let draft = try await queue.store.database.pendingImport(id: id) {
          drafts.append(draft)
        }
      }
    }
    return drafts
  }

  /// A session on imports that already exist.
  /// - Returns: `nil` when none of `ids` exists any more.
  public static func editing(
    _ ids: [UUID], queue: ImportQueue, store: DocumentStore
  ) async throws -> ImportEditSession? {
    let drafts = try await drafts(ids, queue: queue)
    guard !drafts.isEmpty else { return nil }
    return ImportEditSession(queue: queue, store: store, drafts: drafts, isNew: false)
  }

  /// Deletes the drafts not saved, for "Discard N".
  public func discardUnsaved() async throws {
    try await queue.store.discardDrafts(unsaved)
  }
}
