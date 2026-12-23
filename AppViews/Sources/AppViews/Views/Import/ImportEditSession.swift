//
//  ImportEditSession.swift
//  AppViews
//

import AppShared
import Foundation
import Observation
import Persistence

/// The draft an add document sheet edits, and what closing the sheet does
/// with it.
@MainActor
@Observable
public final class ImportEditSession: Identifiable {
  public nonisolated let id = UUID()

  @ObservationIgnored public let queue: ImportQueue
  public let editor: ImportDraftEditor
  /// Whether the draft was made for this session. Closing asks what to do
  /// with a new draft; one that existed before simply stays.
  public let isNew: Bool

  public init(
    queue: ImportQueue, store: DocumentStore, draft: PendingImport, isNew: Bool = true
  ) {
    self.queue = queue
    self.isNew = isNew
    editor = ImportDraftEditor(store: store, imports: queue.store, pending: draft)
  }

  /// Saves the draft for upload.
  public func save() async throws {
    try await queue.save([editor.id], of: editor.pending.record.serverId)
  }

  /// Deletes the draft, unless it was saved.
  public func discard() async throws {
    try await queue.store.discard([editor.id], in: [.draft])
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
}
