//
//  ImportDraftEditor.swift
//  AppViews
//

import AppShared
import DataModel
import Foundation
import Observation
import Persistence
import SwiftUI

/// Edits one draft import through the per-field edit sheets. Every change is
/// written to the draft's row at once, so a draft closed at any point is as
/// the form last showed it.
@MainActor
@Observable
public final class ImportDraftEditor: DocumentFieldEditor, Identifiable, Hashable {
  public let store: DocumentStore
  @ObservationIgnored let imports: ImportStore

  public private(set) var pending: PendingImport
  public private(set) var document: ProtoDocument
  public let suggestions = Suggestions()
  /// The size of the images chosen last, until it is written. The smaller images
  /// are made before that.
  var pendingReduction: Bool?

  public nonisolated let id: UUID

  public var allowsEmptyTitle: Bool { true }
  public var allowsRemovingCreated: Bool { true }

  /// - Parameter store: the store of the server the draft belongs to, for the
  ///   elements to pick from and their names.
  public init(store: DocumentStore, imports: ImportStore, pending: PendingImport) {
    self.store = store
    self.imports = imports
    self.pending = pending
    id = pending.id
    document = pending.protoDocument
  }

  public nonisolated static func == (lhs: ImportDraftEditor, rhs: ImportDraftEditor) -> Bool {
    lhs === rhs
  }

  public nonisolated func hash(into hasher: inout Hasher) {
    hasher.combine(ObjectIdentifier(self))
  }

  public var useOriginalFilename: Bool { pending.record.metadata.useOriginalFilename }

  /// Where the files are that the draft is uploaded with, in order.
  public var fileURLs: [URL] {
    pending.files.map { imports.files.uploadURL(for: $0, of: pending) }
  }

  public func edit(_ change: (inout ProtoDocument) -> Void) async throws {
    var changed = document
    change(&changed)
    let hadCreated = document.created != nil
    let hasCreated = changed.created != nil
    try await persist(changed, useOriginalFilename: useOriginalFilename)
    // Removing or setting the date is remembered for the next import.
    if hasCreated != hadCreated { ImportDefaults.shared.includesCreated = hasCreated }
  }

  public func setUseOriginalFilename(_ value: Bool) async throws {
    try await persist(document, useOriginalFilename: value)
    ImportDefaults.shared.useOriginalFilename = value
  }

  func setReducesImages(_ value: Bool) async throws {
    pending.record = try await imports.setReducesImages(
      value, drafts: [pending.id], of: pending.record.serverId)[0]
  }

  /// Shows the draft as it is after it was moved to another server.
  func adopt(moved record: PendingImportRecord) {
    withAnimation {
      pending.record = record
      document = pending.protoDocument
    }
  }

  private func persist(_ document: ProtoDocument, useOriginalFilename: Bool) async throws {
    let metadata = PendingImportMetadata(
      document: document, useOriginalFilename: useOriginalFilename,
      names: ImportElementNames(store: store), previous: pending.record.metadata)
    pending.record = try await imports.updateMetadata(
      id: pending.id, of: pending.record.serverId
    ) { $0 = metadata }
    self.document = document
  }
}
