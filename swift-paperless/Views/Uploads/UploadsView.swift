//
//  UploadsView.swift
//  swift-paperless
//

import AppShared
import AppViews
import DataModel
import Networking
import Persistence
import SwiftUI
import os

/// What was added on this device and where it is on its way to the server.
struct UploadsView: View {
  @State private var navPath: [NavigationState] = []

  @Environment(DocumentStore.self) private var store

  var body: some View {
    NavigationStack(path: $navPath) {
      UploadsList(navPath: $navPath)
        .navigationTitle(Text(.imports(.uploadsTitle)))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: NavigationState.self) { nav in
          switch nav {
          case .detail(let document):
            DocumentDetailView(store: store, document: document, navPath: $navPath)
          case .importDetail(let id):
            ImportDetailView(importID: id, navPath: $navPath)
          default:
            EmptyView()
          }
        }
    }
    .task {
      store.startTaskPolling()
    }
  }
}

extension ImportActivitySnapshot.Section {
  /// The sections in the order the list shows them.
  static let displayOrder: [Self] = [.uploading, .needsAttention, .drafts, .processing, .recent]
}

private struct UploadsList: View {
  @Binding var navPath: [NavigationState]

  @Environment(DocumentStore.self) private var store
  @Environment(ImportActivityModel.self) private var activity: ImportActivityModel?
  @Environment(ConnectionManager.self) private var connectionManager
  @Environment(\.importQueue) private var queue
  @EnvironmentObject private var errorController: ErrorController

  @State private var selection = Set<ImportActivityItem.ID>()
  @State private var editMode: EditMode = .inactive

  private var snapshot: ImportActivitySnapshot {
    activity?.snapshot ?? ImportActivitySnapshot()
  }

  private var isEmpty: Bool {
    ImportActivitySnapshot.Section.displayOrder.allSatisfy { snapshot[$0].isEmpty }
  }

  private func header(_ section: ImportActivitySnapshot.Section) -> LocalizedStringResource {
    switch section {
    case .uploading:
      let items = snapshot[.uploading]
      let sending = items.count { $0.pending.record.state == .uploading }
      return sending > 0
        ? .imports(.sectionUploading(sending, items.count))
        : .imports(.sectionWaiting(items.count))
    case .needsAttention: return .imports(.sectionNeedsAttention)
    case .drafts: return .imports(.sectionDrafts)
    case .processing: return .imports(.sectionProcessing)
    case .recent: return .imports(.sectionRecent)
    }
  }

  /// The status line, naming the server for an import of another one.
  private func subtitle(_ item: ImportActivityItem) -> String? {
    guard item.serverID != store.activeServerID,
      let label = connectionManager.connections[item.serverID]?.label
    else { return nil }
    return ImportStatusText.joined([
      ImportStatusText.subtitle(of: item), String(localized: .imports(.otherServer(label))),
    ])
  }

  /// Whether dismissing applies, which only removes the record.
  private func canDismiss(_ item: ImportActivityItem) -> Bool {
    item.pending.record.state == .consumed
  }

  private func canDiscard(_ item: ImportActivityItem) -> Bool {
    PendingImportRecord.State.unsent.contains(item.pending.record.state)
  }

  /// Acknowledges the items' server tasks and removes finished imports from
  /// the history.
  private func dismiss(_ items: [ImportActivityItem]) async {
    let items = items.filter(canDismiss)
    do {
      let tasks = items.filter { $0.serverID == store.activeServerID }.compactMap(\.task?.id)
      if !tasks.isEmpty {
        try await store.acknowledge(tasks: tasks)
      }
      try await queue?.discard(items.map(\.id))
    } catch {
      Logger.shared.error("Error dismissing \(items.count) upload(s): \(error)")
      errorController.push(mutationError: error)
    }
  }

  private func retry(_ id: UUID) {
    Task {
      do {
        try await queue?.retry(id)
      } catch {
        errorController.push(error: error)
      }
    }
  }

  private func discard(_ ids: [UUID]) {
    Task {
      do {
        try await queue?.discard(ids)
      } catch {
        errorController.push(error: error)
      }
    }
  }

  private func row(_ item: ImportActivityItem) -> some View {
    let content = ImportActivityRow(item: item, subtitle: subtitle(item)) {
      if item.attention == .failed || item.attention == .rejected {
        Button {
          retry(item.id)
        } label: {
          Text(.imports(.actionRetry))
            .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
      }
    }
    return NavigationLink(value: NavigationState.importDetail(item.id)) { content }
      .swipeActions(edge: .trailing, allowsFullSwipe: canDismiss(item)) {
        if canDismiss(item) {
          Button {
            Task { await dismiss([item]) }
          } label: {
            Label(localized: .tasks(.acknowledge), systemImage: "checkmark")
          }
        } else if canDiscard(item) {
          Button(role: .destructive) {
            discard([item.id])
          } label: {
            Label(localized: .imports(.actionDiscardShort), systemImage: "trash")
          }
        }
      }
  }

  private var list: some View {
    List(selection: $selection) {
      ForEach(ImportActivitySnapshot.Section.displayOrder, id: \.self) { section in
        let items = snapshot[section]
        if !items.isEmpty {
          Section {
            ForEach(items) { row($0) }
          } header: {
            Text(header(section))
          } footer: {
            if section
              == ImportActivitySnapshot.Section.displayOrder.last(where: {
                !snapshot[$0].isEmpty
              })
            {
              Text(.imports(.uploadsFooter))
            }
          }
        }
      }
    }
  }

  private var dismissable: [ImportActivityItem] {
    ImportActivitySnapshot.Section.displayOrder.flatMap { snapshot[$0] }.filter(canDismiss)
  }

  var body: some View {
    ZStack {
      if !isEmpty {
        list
          .transition(.opacity)
      } else {
        ContentUnavailableView(
          String(localized: .imports(.uploadsEmptyTitle)),
          systemImage: "tray",
          description: Text(.imports(.uploadsEmptyDescription)))
      }
    }
    .animation(.default, value: snapshot)
    .animation(.default, value: editMode)
    .environment(\.editMode, $editMode)

    // Opening the list is what clears finished imports from the badge.
    .task {
      await activity?.markSeen()
    }
    .onChange(of: snapshot.badgeCount) {
      Task { await activity?.markSeen() }
    }

    .refreshable {
      store.startTaskPolling()
      await store.fetchTasks()
      await activity?.refresh()
      await queue?.resume()
    }

    .toolbar {
      ToolbarItem(placement: .topBarLeading) {
        if editMode == .inactive {
          CancelIconButton()
        } else if selection.isEmpty {
          Button(String(localized: .tasks(.acknowledgeAll)), role: .destructive) {
            Task {
              await dismiss(dismissable)
              editMode = .inactive
            }
          }
          .disabled(dismissable.isEmpty)
        } else {
          let selected = dismissable.filter { selection.contains($0.id) }
          Button(
            String(localized: .tasks(.acknowledgeN(UInt(selected.count)))), role: .destructive
          ) {
            Task {
              await dismiss(selected)
              selection = []
            }
          }
          .disabled(selected.isEmpty)
        }
      }

      ToolbarItem(placement: .topBarTrailing) {
        if editMode == .inactive {
          Button(String(localized: .app(.select))) {
            editMode = .active
          }
          .disabled(isEmpty)
        } else {
          Button(String(localized: .app(.done))) {
            editMode = .inactive
            selection = []
          }
        }
      }
    }
  }
}
