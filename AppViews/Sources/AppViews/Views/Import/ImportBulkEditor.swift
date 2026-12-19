//
//  ImportBulkEditor.swift
//  AppViews
//

import AppShared
import DataModel
import Foundation
import Observation
import Persistence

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
  /// The shared fields. Its title is not used.
  public var document: ProtoDocument
  public var titles: [UUID: String]
  public let suggestions = Suggestions()

  public var allowsRemovingCreated: Bool { true }

  private var imports: ImportStore { queue.store }

  /// - Parameter drafts: at least one; the shared fields start as the first
  ///   one's.
  public init(queue: ImportQueue, store: DocumentStore, drafts: [PendingImport], isNew: Bool) {
    precondition(!drafts.isEmpty)
    self.queue = queue
    self.store = store
    self.isNew = isNew
    self.drafts = drafts
    document = drafts[0].protoDocument
    titles = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0.record.metadata.title) })
  }

  public var ids: [UUID] { drafts.map(\.id) }

  /// Several photos as one PDF: a single draft of more than one file.
  public var isCombined: Bool { drafts.count == 1 && drafts[0].files.count > 1 }

  /// Whether the choice between one PDF and separate documents exists.
  public var canChooseGrouping: Bool { isCombined || ImportStore.canCombine(drafts) }

  public var fileCount: Int { drafts.reduce(0) { $0 + $1.files.count } }

  public func fileURLs(of draft: PendingImport) -> [URL] {
    draft.files.map { imports.files.url(for: $0) }
  }

  public func updateDocument() async throws {
    try await persist(document)
  }

  public func updateDocument(_ change: (inout ProtoDocument) -> Void) async throws {
    var changed = document
    change(&changed)
    try await persist(changed)
  }

  /// Writes the shared fields and the titles to every draft.
  public func persist() async throws {
    try await persist(document)
  }

  private func persist(_ document: ProtoDocument) async throws {
    let metadata = PendingImportMetadata(
      document: document, useOriginalFilename: drafts[0].record.metadata.useOriginalFilename,
      names: ImportElementNames(store: store), previous: drafts[0].record.metadata)
    try await imports.applyShared(metadata, titles: titles, to: ids)
    self.document = document
    try await reload()
  }

  /// Reads the drafts again and drops those that are no longer drafts, as
  /// after one was saved or discarded from its own sheet.
  public func reload() async throws {
    var current: [PendingImport] = []
    for id in ids {
      if let pending = try await imports.database.pendingImport(id: id),
        pending.record.state == .draft
      {
        current.append(pending)
      }
    }
    adopt(current)
  }

  private func adopt(_ drafts: [PendingImport]) {
    self.drafts = drafts
    titles = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0.record.metadata.title) })
  }

  /// Makes one document of all the photos, or one of each.
  public func setCombined(_ combined: Bool) async throws {
    guard combined != isCombined else { return }
    try await persist()
    if combined {
      adopt([try await imports.combine(ids)])
    } else if let draft = drafts.first {
      adopt(try await imports.split(draft.id))
    }
  }

  /// Saves every draft for upload.
  public func saveAll() async throws {
    try await persist()
    try await queue.save(ids)
  }

  public func discardAll() async throws {
    try await imports.discardDrafts(ids)
  }
}
