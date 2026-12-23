//
//  ImportEditPresentation.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI

/// Which sheet edits a set of drafts: the form of a single document, or the
/// bulk sheet with shared fields.
@MainActor
public enum ImportEditPresentation: Identifiable {
  case single(ImportEditSession)
  case bulk(ImportBulkEditor)

  public nonisolated var id: UUID {
    switch self {
    case .single(let session): session.id
    case .bulk(let editor): editor.id
    }
  }

  /// Several drafts open in the bulk sheet, and so do photos combined into
  /// one document, for its choice between one PDF and separate documents. The
  /// pages of a scan stay one document.
  /// - Returns: `nil` without drafts.
  public static func make(
    drafts: [PendingImport], isNew: Bool, queue: ImportQueue, store: DocumentStore
  ) -> ImportEditPresentation? {
    guard !drafts.isEmpty else { return nil }
    if drafts.count > 1 || (drafts[0].files.count > 1 && !drafts[0].isScan) {
      return .bulk(ImportBulkEditor(queue: queue, store: store, drafts: drafts, isNew: isNew))
    }
    return .single(ImportEditSession(queue: queue, store: store, draft: drafts[0], isNew: isNew))
  }

  /// A presentation of imports that already exist, taking those that are
  /// queued, failed or rejected back to drafts first.
  /// - Returns: `nil` when none of `ids` exists any more.
  public static func editing(
    _ ids: [UUID], queue: ImportQueue, store: DocumentStore
  ) async throws -> ImportEditPresentation? {
    let drafts = try await ImportEditSession.drafts(ids, queue: queue)
    return make(drafts: drafts, isNew: false, queue: queue, store: store)
  }
}

extension ImportEditPresentation: Hashable {
  public nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
  public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The sheet of an ``ImportEditPresentation``.
public struct ImportEditSheet: View {
  let presentation: ImportEditPresentation
  let pushed: Bool
  let onSaved: () -> Void

  /// - Parameters:
  ///   - pushed: shown in a navigation stack that is already there.
  ///   - onSaved: called when a draft was saved for upload.
  public init(
    _ presentation: ImportEditPresentation, pushed: Bool = false,
    onSaved: @escaping () -> Void = {}
  ) {
    self.presentation = presentation
    self.pushed = pushed
    self.onSaved = onSaved
  }

  public var body: some View {
    switch presentation {
    case .single(let session):
      AddDocumentSheet(session: session, onSaved: { _ in onSaved() }, pushed: pushed)
    case .bulk(let editor):
      ImportBulkEditSheet(editor: editor, onSaved: { _ in onSaved() }, pushed: pushed)
    }
  }
}
