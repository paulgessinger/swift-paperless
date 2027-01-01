//
//  ShareImportModel.swift
//  AppViews
//

import AppShared
import Foundation
import Observation
import Persistence
import os

/// One share into the app: its drafts, what was saved for upload, and which
/// screen the Share Extension shows.
///
/// The items are drafts from the start, so a share the system ends early
/// leaves them for the app. Closing an edit sheet ends the share; what was
/// saved before is shown uploading first.
@MainActor
@Observable
public final class ShareImportModel {
  public enum Phase {
    case editing(ImportEditPresentation)
    /// What was saved, uploading or done.
    case status
  }

  public let queue: ImportQueue
  public let store: DocumentStore
  public let activity: ImportActivityModel
  /// The server the drafts are for.
  public private(set) var server: StoredConnection
  /// The drafts are being moved to another server.
  public private(set) var isSwitchingServer = false
  /// Smaller images are being made for the drafts, which stay on their server
  /// until then.
  public var isPreparingImages: Bool {
    switch phase {
    case .editing(.single(let session)): session.editor.pendingReduction != nil
    case .editing(.bulk(let editor)): editor.pendingReduction != nil
    case .status: false
    }
  }
  @ObservationIgnored private let close: () -> Void

  public private(set) var phase: Phase
  /// The imports saved for upload, in that order.
  public private(set) var saved: [UUID] = []
  /// Whether an upload this share started may still be running.
  public private(set) var isUploading = false
  /// The form of a share of one item, which stays on screen while it uploads.
  public private(set) var singleEditor: ImportDraftEditor?

  @ObservationIgnored private var waiting: Task<Void, Never>?

  /// - Parameters:
  ///   - drafts: the share's items, at least one.
  ///   - close: ends the extension's request.
  public init(
    queue: ImportQueue, store: DocumentStore, activity: ImportActivityModel,
    server: StoredConnection,
    drafts: [PendingImport], close: @escaping () -> Void
  ) {
    precondition(!drafts.isEmpty)
    self.queue = queue
    self.store = store
    self.activity = activity
    self.server = server
    self.close = close
    let presentation = ImportEditPresentation.make(
      drafts: drafts, isNew: true, queue: queue, store: store)
    singleEditor = if case .single(let session) = presentation { session.editor } else { nil }
    phase = presentation.map { .editing($0) } ?? .status
    activity.start()
  }

  /// Moves the drafts to `target`, for this share only: the app stays on its
  /// server. What was picked from the old server's elements is dropped, and
  /// the new server's default tags are set. The editor stays the same, so the
  /// screen does too.
  public func switchServer(to target: StoredConnection) async throws {
    guard case .editing(let presentation) = phase, !isSwitchingServer, !isPreparingImages,
      target.id != server.id
    else { return }
    isSwitchingServer = true
    defer { isSwitchingServer = false }
    let ids: [UUID]
    switch presentation {
    case .single(let session):
      ids = [session.editor.id]
    case .bulk(let editor):
      // The titles as edited so far.
      try await editor.persist()
      ids = editor.ids
    }
    // Leaves the store on the old server if it throws.
    try await store.activate(connection: target)
    let tags = await store.importDefaults().tags
    let moved: [PendingImportRecord]
    do {
      moved = try await queue.store.move(ids, to: target.id, tags: tags)
    } catch {
      // The drafts are still for the old server, and so should the store be.
      // Its session was in use a moment ago, so this is not expected to fail.
      try? await store.activate(connection: server)
      throw error
    }
    server = target
    Task { try? await store.sync() }
    switch presentation {
    case .single(let session): session.editor.adopt(moved: moved[0])
    case .bulk(let editor): editor.adopt(moved: moved, tags: tags)
    }
  }

  public var summary: ImportShareSummary {
    ImportShareSummary(ids: saved, snapshot: activity.snapshot)
  }

  /// Follows the uploads of drafts an edit sheet saved. The share ends by
  /// itself once the server has all of them.
  public func didSave(_ ids: [UUID]) {
    saved.append(contentsOf: ids)
    isUploading = true
    waiting?.cancel()
    waiting = Task {
      await queue.waitForUploads()
      // The engine's last state change may not have reached the observation.
      try? await activity.refresh()
      guard !Task.isCancelled else { return }
      isUploading = false
      guard summary.isComplete, case .status = phase else { return }
      // Long enough to read "Uploaded".
      try? await Task.sleep(for: .seconds(1.2))
      guard !Task.isCancelled else { return }
      close()
    }
  }

  /// An edit sheet closed: shows what it saved, or ends the share if that is
  /// nothing.
  public func editingFinished() {
    if saved.isEmpty {
      close()
    } else {
      phase = .status
      if !isUploading, summary.isComplete { close() }
    }
  }

  public func done() {
    close()
  }
}
