//
//  ImportEditPresentation.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI

/// Which sheet edits a set of drafts: the pager of single documents, or the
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

  /// New drafts open one by one, except photos combined into one document,
  /// which open in the bulk sheet for its choice between one PDF and separate
  /// documents. With `bulk`, any set opens in the bulk sheet.
  /// - Returns: `nil` without drafts.
  public static func make(
    drafts: [PendingImport], isNew: Bool, bulk: Bool = false, queue: ImportQueue,
    store: DocumentStore
  ) -> ImportEditPresentation? {
    guard !drafts.isEmpty else { return nil }
    if bulk || drafts.contains(where: { $0.files.count > 1 }) {
      return .bulk(ImportBulkEditor(queue: queue, store: store, drafts: drafts, isNew: isNew))
    }
    return .single(ImportEditSession(queue: queue, store: store, drafts: drafts, isNew: isNew))
  }

  /// A presentation of imports that already exist, taking those that are
  /// queued, failed or rejected back to drafts first. Several open in the
  /// bulk sheet.
  /// - Returns: `nil` when none of `ids` exists any more.
  public static func editing(
    _ ids: [UUID], queue: ImportQueue, store: DocumentStore
  ) async throws -> ImportEditPresentation? {
    let drafts = try await ImportEditSession.drafts(ids, queue: queue)
    return make(drafts: drafts, isNew: false, bulk: drafts.count > 1, queue: queue, store: store)
  }
}

/// The sheet of an ``ImportEditPresentation``.
public struct ImportEditSheet: View {
  let presentation: ImportEditPresentation
  let onSaved: () -> Void

  /// - Parameter onSaved: called when a draft was saved for upload.
  public init(_ presentation: ImportEditPresentation, onSaved: @escaping () -> Void = {}) {
    self.presentation = presentation
    self.onSaved = onSaved
  }

  public var body: some View {
    switch presentation {
    case .single(let session):
      AddDocumentSheet(session: session, onSaved: { _ in onSaved() })
    case .bulk(let editor):
      ImportBulkEditSheet(editor: editor, onSaved: { _ in onSaved() })
    }
  }
}
