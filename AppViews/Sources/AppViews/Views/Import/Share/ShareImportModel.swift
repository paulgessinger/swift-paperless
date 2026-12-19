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
    /// Several items and what to do with them.
    case overview
    case editing(ImportEditPresentation)
    /// What was saved, uploading or done.
    case status
  }

  public let queue: ImportQueue
  public let store: DocumentStore
  public let activity: ImportActivityModel
  /// The name of the server the drafts are for.
  public let serverLabel: String
  @ObservationIgnored private let close: () -> Void

  public private(set) var phase: Phase
  public private(set) var drafts: [PendingImport]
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
    queue: ImportQueue, store: DocumentStore, activity: ImportActivityModel, serverLabel: String,
    drafts: [PendingImport], close: @escaping () -> Void
  ) {
    precondition(!drafts.isEmpty)
    self.queue = queue
    self.store = store
    self.activity = activity
    self.serverLabel = serverLabel
    self.drafts = drafts
    self.close = close
    if drafts.count == 1 {
      let session = ImportEditSession(queue: queue, store: store, drafts: drafts)
      singleEditor = session.editors[0]
      phase = .editing(.single(session))
    } else {
      phase = .overview
    }
    activity.start()
  }

  public var summary: ImportShareSummary {
    ImportShareSummary(ids: saved, snapshot: activity.snapshot)
  }

  public func uploadAll() {
    phase = .editing(
      .bulk(ImportBulkEditor(queue: queue, store: store, drafts: drafts, isNew: true)))
  }

  public func editIndividually() {
    phase = .editing(.single(ImportEditSession(queue: queue, store: store, drafts: drafts)))
  }

  /// Leaves the drafts for the app.
  public func finishInApp() {
    close()
  }

  /// Deletes the drafts and ends the share.
  public func cancel() {
    Task {
      do {
        try await queue.store.discardDrafts(drafts.map(\.id))
      } catch {
        Logger.shared.error("Discarding shared drafts failed: \(error)")
      }
      close()
    }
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
      await activity.refresh()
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
