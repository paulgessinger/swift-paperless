//
//  OfflineStorageSection.swift
//  swift-paperless
//
//  How much disk the offline data takes: the database, downloaded document
//  files, their OCR text and thumbnails, and a way to remove those files. Its own view so the Offline & Sync
//  screen only has to place it.
//

import AppShared
import Common
import SwiftUI

struct OfflineStorageSection: View {
  @Environment(DocumentStore.self) private var store
  @Environment(ConnectionManager.self) private var connectionManager
  @EnvironmentObject private var errorController: ErrorController

  /// `nil` until the first measurement lands; the rows show a spinner rather
  /// than a misleading "Zero KB" meanwhile.
  @State private var usage: OfflineStorageUsage?
  /// Bumped per measurement, so an older one that finishes late is dropped.
  @State private var generation = 0
  @State private var removalRequested = false
  @State private var removing = false

  var body: some View {
    CustomSection {
      VStack(spacing: 0) {
        sizeRow(
          String(localized: .settings(.offlineStorageDatabase)), bytes: usage?.database.bytes,
          caption: databaseCaption)
        Divider()
        sizeRow(
          String(localized: .settings(.offlineStorageDocuments)),
          bytes: usage?.files.documents.bytes,
          caption: documentsCaption)
        Divider()
        sizeRow(String(localized: .settings(.offlineStorageText)), bytes: usage?.files.text.bytes)
        Divider()
        sizeRow(
          String(localized: .settings(.offlineStorageThumbnails)),
          bytes: usage?.files.thumbnails.bytes)
        Divider()
        sizeRow(String(localized: .settings(.offlineSyncTotal)), bytes: usage?.totalBytes)
        Divider()
        CustomSectionRow { removeButton }
      }
    } header: {
      Text(.settings(.offlineStorageHeader))
    } footer: {
      Text(.settings(.offlineStorageFooter))
    }
    // Measure on appear, and again whenever a sync starts or finishes, so a
    // "Sync now" or fill run on this screen shows its effect without leaving
    // and coming back. Not on every progress tick: the database is walked
    // each time, so it's too heavy to repeat per document.
    //
    // Every server, not just the active one: these rows are the all-servers
    // total, and a background sweep of an inactive server grows the same
    // database and the same blob store. Gating on `store.isSyncing` left the
    // figures stale until the active server happened to sync.
    // Re-measured when sync work starts or ends, and when the library's
    // downloads drain, which move the figures without any step running.
    .task(
      id: RefreshKey(syncing: store.isAnyServerSyncing, downloading: store.libraryFilesInFlight > 0)
    ) {
      await remeasure()
    }
    // And while on screen, whenever the file index grows or shrinks: a
    // document opened, thumbnails stored while scrolling, an eviction pass.
    // At most once a second; the stream keeps only the newest change.
    .task {
      guard let changes = store.fileIndexChanges() else { return }
      var first = true
      do {
        for try await _ in changes {
          // The stream's initial value; the task above measured already.
          if first {
            first = false
            continue
          }
          // The second runs alongside the scan, not after it.
          async let pause: Void = Task.sleep(for: .seconds(1))
          await remeasure()
          try await pause
        }
      } catch {}
    }
  }

  /// Not while a sync runs: it would fetch again what is being removed.
  private var canRemove: Bool {
    !removing && !store.isAnyServerSyncing
      && removableBytes > 0
  }

  /// Every server's files and the resized thumbnails. Not what Nuke's `URLCache`
  /// reports, which is never zero.
  private var removableBytes: Int64 {
    guard let usage else { return 0 }
    return usage.files.bytesByServer.values.reduce(0, +) + usage.variantBytes
  }

  private var removeButton: some View {
    Button(role: .destructive) {
      removalRequested = true
    } label: {
      Text(.settings(.offlineStorageRemove))
        .foregroundStyle(canRemove ? Color.red : Color.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!canRemove)
    .confirmationDialog(
      String(localized: .settings(.offlineStorageRemoveTitle)),
      isPresented: $removalRequested,
      titleVisibility: .visible
    ) {
      let bytes = usage?.files.bytesByServer ?? [:]
      if connectionManager.connections.count > 1,
        let serverID = connectionManager.activeConnectionId
      {
        Button(
          String(
            localized: .settings(
              .offlineStorageRemoveThisServer(byteText(bytes[serverID] ?? 0)))),
          role: .destructive
        ) {
          Task { await removeDownloads(serverID: serverID) }
        }
        Button(
          String(
            localized: .settings(
              .offlineStorageRemoveAllServers(byteText(removableBytes)))),
          role: .destructive
        ) {
          Task { await removeDownloads(serverID: nil) }
        }
      } else {
        Button(String(localized: .settings(.offlineStorageRemove)), role: .destructive) {
          Task { await removeDownloads(serverID: nil) }
        }
      }
      Button(String(localized: .app(.cancel)), role: .cancel) {}
    } message: {
      Text(.settings(.offlineStorageRemoveMessage))
    }
  }

  /// `nil` removes every server's.
  private func removeDownloads(serverID: UUID?) async {
    removing = true
    defer { removing = false }
    do {
      try await store.removeDownloads(serverID: serverID)
    } catch {
      errorController.push(error: error)
    }
    // The resized thumbnails go without a change to the file index.
    await remeasure()
  }

  private func byteText(_ bytes: Int64) -> String {
    bytes.formatted(.byteCount(style: .file))
  }

  private func remeasure() async {
    generation += 1
    let current = generation
    let measured = await store.storageUsage()
    // The detached scan ignores cancellation, so a superseded one can still
    // finish after a newer one; drop its result.
    guard !Task.isCancelled, current == generation else { return }
    usage = measured
  }

  /// The file count, plus the active server's share once another server has
  /// downloads too. The share belongs here rather than under Total: the
  /// database and thumbnails are shared and can't be split by server.
  private var documentsCaption: Text? {
    guard let usage else { return nil }
    let total = usage.files.documents
    let files = String(localized: .settings(.offlineStorageFileCount(total.files)))
    guard let id = connectionManager.activeConnectionId else { return Text(files) }
    let thisServer = usage.files.documentsByServer[id] ?? .zero
    // With just the one server the share would repeat the row's own figure.
    guard thisServer != total else { return Text(files) }
    return Text(
      .settings(
        .offlineStorageThisServer(files, thisServer.bytes.formatted(.byteCount(style: .file)))))
  }

  /// The search index's share, while there are texts to search. Without them
  /// what is left is the index's bookkeeping.
  private var databaseCaption: Text? {
    guard let usage, usage.files.text.files > 0 else { return nil }
    return Text(.settings(.offlineStorageSearchIndex(byteText(usage.textIndexBytes))))
  }

  @ViewBuilder
  private func sizeRow(_ title: String, bytes: Int64?, caption: Text? = nil) -> some View {
    CustomSectionRow {
      LabeledContent {
        if let bytes {
          Text(bytes.formatted(.byteCount(style: .file)))
            .foregroundStyle(.secondary)
        } else {
          ProgressView()
        }
      } label: {
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
          if let caption {
            caption
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
  }
}

private struct RefreshKey: Equatable {
  let syncing: Bool
  let downloading: Bool
}
