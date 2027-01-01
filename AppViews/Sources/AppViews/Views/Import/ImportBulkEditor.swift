//
//  ImportBulkEditor.swift
//  AppViews
//

import AppShared
import DataModel
import Foundation
import Observation
import Persistence
import SwiftUI

/// Edits several drafts at once: every field but the title is shared, and
/// each draft has its own title. A change to a shared field is written to all
/// drafts at once; titles are written with it and when the sheet saves or
/// closes.
@MainActor
@Observable
public final class ImportBulkEditor: DocumentFieldEditor, Identifiable {
  public nonisolated let id = UUID()

  public let store: DocumentStore
  @ObservationIgnored public let queue: ImportQueue
  /// Whether the drafts were made for this sheet; see ``ImportEditSession``.
  public let isNew: Bool

  public private(set) var drafts: [PendingImport]
  /// The server the drafts are edited for.
  @ObservationIgnored private var serverID: UUID
  /// What the drafts have in common. Its title is not used.
  public private(set) var document: ProtoDocument
  /// `document` as it is stored on the drafts: what edits are compared with.
  @ObservationIgnored private var stored: ProtoDocument
  /// The titles edited here and not stored yet. A title that was not edited is
  /// not written, since the draft's own form may have changed it.
  private var editedTitles: [UUID: String] = [:]
  /// What the photos were before they were combined here.
  @ObservationIgnored private var combination: ImportCombination?
  public let suggestions = Suggestions()
  /// The size of the images chosen last, until it is written. The smaller images
  /// are made before that.
  var pendingReduction: Bool?

  public var allowsRemovingCreated: Bool { true }

  private var imports: ImportStore { queue.store }

  /// - Parameter drafts: at least one.
  public init(queue: ImportQueue, store: DocumentStore, drafts: [PendingImport], isNew: Bool) {
    precondition(!drafts.isEmpty)
    self.queue = queue
    self.store = store
    self.isNew = isNew
    self.drafts = drafts
    serverID = drafts[0].record.serverId
    stored = Self.commonDocument(of: drafts)
    document = stored
  }

  public func title(of draft: PendingImport) -> String {
    editedTitles[draft.id] ?? draft.record.metadata.title
  }

  public func setTitle(_ title: String, of draft: PendingImport) {
    editedTitles[draft.id] = title
  }

  private static func commonDocument(of drafts: [PendingImport]) -> ProtoDocument {
    guard var common = drafts.first else { return ProtoDocument() }
    common.record.metadata = .common(to: drafts.map(\.record.metadata))
    return common.protoDocument
  }

  public var ids: [UUID] { drafts.map(\.id) }

  /// A draft as a row of the list. The row of the first draft keeps its id
  /// when the photos are combined or split, which replaces the drafts, so it
  /// stays in place while the others go or come.
  public struct Row: Identifiable {
    public let id: UUID
    public let draft: PendingImport
  }

  /// The row ids of drafts that took the place of another one.
  private var rowIDs: [UUID: UUID] = [:]

  public var rows: [Row] {
    drafts.map { Row(id: rowID(of: $0.id), draft: $0) }
  }

  public func rowID(of id: UUID) -> UUID { rowIDs[id] ?? id }

  /// The shared fields in which the drafts have different values.
  public var differing: Set<PendingImportMetadata.SharedField> {
    PendingImportMetadata.differing(in: drafts.map(\.record.metadata))
  }

  /// Several photos as one PDF: a single draft of more than one file.
  public var isCombined: Bool { drafts.count == 1 && drafts[0].files.count > 1 }

  /// Whether the choice between one PDF and separate documents exists.
  public var canChooseGrouping: Bool {
    isCombined && !drafts[0].isScan || ImportStore.canCombine(drafts)
  }

  public var fileCount: Int { drafts.reduce(0) { $0 + $1.files.count } }

  /// Where the files are that the draft is uploaded with, in order.
  public func fileURLs(of draft: PendingImport) -> [URL] {
    draft.files.map { imports.files.uploadURL(for: $0, of: draft) }
  }

  /// The files of all drafts.
  public var allFileURLs: [URL] { drafts.flatMap(fileURLs) }

  public func edit(_ change: (inout ProtoDocument) -> Void) async throws {
    var changed = document
    change(&changed)
    try await persist(changed)
  }

  /// Writes the edited shared fields and the titles to every draft.
  public func persist() async throws {
    try await persist(document)
  }

  private func persist(_ document: ProtoDocument) async throws {
    let names = ImportElementNames(store: store)
    let previous = PendingImportMetadata.common(to: drafts.map(\.record.metadata))
    func metadata(_ document: ProtoDocument) -> PendingImportMetadata {
      PendingImportMetadata(
        document: document, useOriginalFilename: previous.useOriginalFilename, names: names,
        previous: previous)
    }
    adopt(
      try await imports.applyShared(
        changesFrom: metadata(stored), to: metadata(document), titles: editedTitles,
        drafts: ids, of: serverID))
  }

  /// Reads the drafts again and drops those that are no longer drafts of the
  /// server.
  public func reload() async throws {
    var current: [PendingImport] = []
    for id in ids {
      if let pending = try await imports.database.pendingImport(id: id),
        pending.record.state == .draft, pending.record.serverId == serverID
      {
        current.append(pending)
      }
    }
    adopt(current)
  }

  /// Shows the drafts as they are after they were moved to another server.
  /// - Parameters:
  ///   - records: one for each of ``ids``, in that order.
  ///   - tags: what the move replaced their tags by.
  func adopt(moved records: [PendingImportRecord], tags: [PendingImportMetadata.Reference]) {
    guard let first = records.first else { return }
    serverID = first.serverId
    combination?.move(tags: tags)
    withAnimation { adopt(records) }
  }

  /// Shows the drafts with changed records, one for each of ``ids``, in that
  /// order.
  private func adopt(_ records: [PendingImportRecord]) {
    adopt(zip(drafts, records).map { PendingImport(record: $1, files: $0.files) })
  }

  private func adopt(_ drafts: [PendingImport]) {
    self.drafts = drafts
    stored = Self.commonDocument(of: drafts)
    document = stored
    editedTitles = editedTitles.filter { id, title in
      drafts.contains { $0.id == id && $0.record.metadata.title != title }
    }
  }

  func setReducesImages(_ value: Bool) async throws {
    try await persist()
    adopt(try await imports.setReducesImages(value, drafts: ids, of: serverID))
  }

  /// Makes one document of all the photos, or one of each.
  public func setCombined(_ combined: Bool) async throws {
    guard combined != isCombined, let first = drafts.first else { return }
    let firstRow = rowID(of: first.id)
    try await persist()
    let replacements: [PendingImport]
    if combined {
      let pdf = try await imports.combine(ids)
      combination = ImportCombination(of: drafts, as: pdf)
      replacements = [pdf]
    } else {
      replacements = try await imports.split(first.id, restoring: combination)
      combination = nil
    }
    rowIDs = [replacements[0].id: firstRow]
    adopt(replacements)
  }

  /// Saves every draft for upload.
  public func saveAll() async throws {
    try await persist()
    try await queue.save(ids, of: serverID)
  }

  /// Deletes one draft and keeps editing the others, with what was edited so
  /// far.
  public func discard(_ id: UUID) async throws {
    try await persist()
    try await imports.discard([id], in: [.draft])
    try await reload()
  }

  public func discardAll() async throws {
    try await imports.discard(ids, in: [.draft])
  }
}
