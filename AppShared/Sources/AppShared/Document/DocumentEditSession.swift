//
//  DocumentEditSession.swift
//  AppShared
//

import Common
import DataModel
import Foundation
import Networking
import Observation

/// Edits to the documents opened in one place, such as a document sheet and the
/// documents opened from it. A document opened twice shares one draft.
@MainActor
@Observable
public final class DocumentEditSession {
  /// Whether edits collect until ``save(in:)``, rather than each being saved on
  /// its own.
  public let collectsEdits: Bool

  private var drafts: [UInt: DocumentDraft] = [:]
  private var saveTask: Task<Void, any Error>?
  /// The number of running saves per document.
  @ObservationIgnored private var savesInFlight: [UInt: Int] = [:]
  /// The newest version received for each document while it was being saved.
  @ObservationIgnored private var heldBack: [UInt: Document] = [:]

  public init(collectsEdits: Bool) {
    self.collectsEdits = collectsEdits
  }

  public var hasUnsavedChanges: Bool { drafts.values.contains(where: \.hasChanges) }

  /// A document with unsaved edits, as the server last sent it.
  public var unsavedDocument: Document? {
    drafts.values.filter(\.hasChanges).map(\.saved).min { $0.id < $1.id }
  }

  public var isSaving: Bool { saveTask != nil }

  /// Adds a document to the session. A draft it already has stays as it is.
  public func open(_ document: Document) {
    if drafts[document.id] == nil {
      drafts[document.id] = DocumentDraft(document)
    }
  }

  public func draft(for id: UInt) -> DocumentDraft? { drafts[id] }

  /// Takes a newer document from the server, keeping the edits on top of it.
  ///
  /// While the document is being saved, it is held back: it may or may not
  /// contain what was sent, so its changes can't be told from edits. A
  /// successful save drops it for the server's answer, a failed one applies it.
  public func receive(_ document: Document) {
    if savesInFlight[document.id] == nil {
      drafts[document.id]?.receive(document)
    } else {
      heldBack[document.id] = document
    }
  }

  /// Applies `change` to a document of this session. If edits don't collect, it
  /// is saved right away, and undone if that fails.
  public func edit(
    _ id: UInt, in store: DocumentStore, _ change: (inout Document) -> Void
  ) async throws {
    guard var draft = drafts[id] else { return }
    change(&draft.edited)
    drafts[id] = draft
    guard !collectsEdits else { return }
    do {
      try await save(id, in: store)
    } catch {
      drafts[id]?.discard()
      throw error
    }
  }

  /// Saves every edited document, each in one request. Stops at the first
  /// failure; that document and the ones after it keep their edits. Joins a
  /// save that is already running.
  public func save(in store: DocumentStore) async throws {
    if let saveTask { return try await saveTask.value }
    let task = Task {
      // In here, so that it is done before anyone waiting for the task resumes.
      defer { saveTask = nil }
      for id in drafts.keys.sorted() where drafts[id]?.hasChanges == true {
        try Task.checkCancellation()
        try await save(id, in: store)
      }
    }
    saveTask = task
    try await task.value
  }

  /// Asks a running save to stop. It usually throws a cancellation error then,
  /// but may still finish. The server may apply a request that reached it.
  public func cancelSave() {
    saveTask?.cancel()
  }

  /// Drops the edits to every document. Does nothing while a save is running.
  public func discard() {
    guard !isSaving else { return }
    for id in drafts.keys { drafts[id]?.discard() }
  }

  /// Drops the edits to one document, such as one that was deleted.
  public func discard(_ id: UInt) {
    drafts[id]?.discard()
  }

  private func save(_ id: UInt, in store: DocumentStore) async throws {
    guard let draft = drafts[id] else { return }
    savesInFlight[id, default: 0] += 1
    defer { endSave(of: id) }
    let updated: Document
    do {
      updated = try await store.updateDocument(draft)
    } catch  where Self.isExpected(error, for: draft, user: store.currentUser) {
      updated = draft.edited
    }
    heldBack[id] = nil
    drafts[id]?.confirm(draft.edited, as: updated)
    TelemetryService.record(.documentEdit)
    ReviewPrompt.current.recordSignificantEvent()
  }

  private func endSave(of id: UInt) {
    let remaining = savesInFlight[id, default: 1] - 1
    savesInFlight[id] = remaining > 0 ? remaining : nil
    if remaining == 0, let document = heldBack.removeValue(forKey: id) {
      receive(document)
    }
  }

  /// A user who gives up their own access gets an error for the answer, although
  /// the server applied the change.
  private static func isExpected(_ error: any Error, for draft: DocumentDraft, user: User?) -> Bool
  {
    guard let user else { return false }
    switch error as? RequestError {
    case .unexpectedStatusCode(.notFound, _):
      return user.canView(draft.saved) && !user.canView(draft.edited)
    default:
      return false
    }
  }
}
