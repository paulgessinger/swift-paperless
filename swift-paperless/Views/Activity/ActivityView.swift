//
//  ActivityView.swift
//  swift-paperless
//

import AppShared
import AppViews
import DataModel
import Networking
import Persistence
import SwiftUI
import os

/// The pending imports of this device and the server's tasks in one list.
struct ActivityView: View {
  @State var navPath: [NavigationState]

  @Environment(DocumentStore.self) private var store
  @Environment(\.importQueue) private var queue
  @EnvironmentObject private var errorController: ErrorController

  /// The drafts open in the add document sheet.
  @State private var editSession: ImportEditPresentation?

  /// Opens imports of the active server in the add document sheet.
  private func edit(_ ids: [UUID]) {
    guard let queue else { return }
    Task {
      do {
        editSession = try await ImportEditPresentation.editing(ids, queue: queue, store: store)
      } catch {
        Logger.shared.error("Unable to edit imports: \(error)")
        errorController.push(error: error)
      }
    }
  }

  init(navPath: [NavigationState] = []) {
    _navPath = State(initialValue: navPath)
  }

  var body: some View {
    NavigationStack(path: $navPath) {
      ActivityList(navPath: $navPath, edit: edit)
        .navigationTitle(Text(.imports(.activityTitle)))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: NavigationState.self) { nav in
          switch nav {
          case .detail(let document):
            DocumentDetailView(store: store, document: document, navPath: $navPath)
          case .task(let task):
            TaskDetailView(task: task)
          case .importDetail(let id):
            ImportDetailView(importID: id, navPath: $navPath, edit: edit)
          default:
            EmptyView()
          }
        }
    }
    .task {
      store.startTaskPolling()
    }
    .sheet(item: $editSession) { session in
      ImportEditSheet(session)
    }
  }
}

extension ImportActivitySnapshot.Section {
  /// The sections in the order the list shows them.
  static let displayOrder: [Self] = [.uploading, .needsAttention, .drafts, .processing, .recent]
}

private struct ActivityList: View {
  @Binding var navPath: [NavigationState]
  let edit: ([UUID]) -> Void

  @Environment(DocumentStore.self) private var store
  @Environment(ImportActivityModel.self) private var activity: ImportActivityModel?
  @Environment(ConnectionManager.self) private var connectionManager
  @Environment(\.importQueue) private var queue
  @EnvironmentObject private var errorController: ErrorController

  @State private var selection = Set<ImportActivityItem.ID>()
  @State private var editMode: EditMode = .inactive
  /// The server whose sign-in sheet is open.
  @State private var reauth: StoredConnection?

  /// Without an activity model, on the in-memory fallback, only the active
  /// server's tasks are known.
  private var snapshot: ImportActivitySnapshot {
    if let activity { return activity.snapshot }
    guard let serverID = store.activeServerID else { return ImportActivitySnapshot() }
    return ImportActivitySnapshot(imports: [], tasks: [serverID: store.tasks])
  }

  private var isEmpty: Bool {
    ImportActivitySnapshot.Section.displayOrder.allSatisfy { snapshot[$0].isEmpty }
  }

  private func header(_ section: ImportActivitySnapshot.Section) -> LocalizedStringResource {
    switch section {
    case .uploading:
      let items = snapshot[.uploading]
      let sending = items.count { $0.pending?.record.state == .uploading }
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

  private func destination(_ item: ImportActivityItem) -> NavigationState? {
    switch item.id {
    case .pendingImport(let id): .importDetail(id)
    case .serverTask: item.task.map { .task($0) }
    }
  }

  /// Whether dismissing applies: a finished import, or a task of the active
  /// server, which is the one that can be acknowledged.
  private func canDismiss(_ item: ImportActivityItem) -> Bool {
    if let pending = item.pending {
      return pending.record.state == .consumed
    }
    return item.serverID == store.activeServerID
  }

  private func canDiscard(_ item: ImportActivityItem) -> Bool {
    guard let state = item.pending?.record.state else { return false }
    return PendingImportRecord.State.unsent.contains(state)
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
      try await queue?.discard(items.compactMap(\.pending?.id))
    } catch {
      Logger.shared.error("Error dismissing \(items.count) activity item(s): \(error)")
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

  private func discard(_ id: UUID) {
    Task {
      do {
        try await queue?.discard([id])
      } catch {
        errorController.push(error: error)
      }
    }
  }

  @ViewBuilder
  private func row(_ item: ImportActivityItem) -> some View {
    let content = ImportActivityRow(item: item, subtitle: subtitle(item)) {
      if let id = item.pending?.id, item.attention == .failed || item.attention == .rejected {
        Button {
          retry(id)
        } label: {
          Text(.imports(.actionRetry))
            .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
      }
    }
    Group {
      if let pending = item.pending, pending.record.state == .draft,
        item.serverID == store.activeServerID
      {
        // A draft has nothing to show but its form.
        Button {
          edit([pending.id])
        } label: {
          content
        }
        .tint(.primary)
      } else if let destination = destination(item) {
        NavigationLink(value: destination) { content }
      } else {
        content
      }
    }
    .swipeActions(edge: .trailing, allowsFullSwipe: canDismiss(item)) {
      if canDismiss(item) {
        Button {
          Task { await dismiss([item]) }
        } label: {
          Label(localized: .tasks(.acknowledge), systemImage: "checkmark")
        }
      } else if let id = item.pending?.id, canDiscard(item) {
        Button(role: .destructive) {
          discard(id)
        } label: {
          Label(localized: .imports(.actionDiscardShort), systemImage: "trash")
        }
      }
    }
  }

  /// The imports queued for a server whose credential was rejected. They
  /// wait rather than fail, so they are listed apart from what needs a retry.
  private var awaitingSignIn: [ImportActivityItem] {
    snapshot[.needsAttention].filter { $0.attention == .signIn }
  }

  private func items(in section: ImportActivitySnapshot.Section) -> [ImportActivityItem] {
    section == .needsAttention
      ? snapshot[section].filter { $0.attention != .signIn } : snapshot[section]
  }

  private func signInBanner(_ connection: StoredConnection, count: Int) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Label {
        Text(.imports(.statusSignIn))
          .fontWeight(.semibold)
      } icon: {
        Image(systemName: "lock.trianglebadge.exclamationmark")
          .foregroundStyle(.orange)
      }
      Text(.imports(.signInBannerMessage(count, connection.label)))
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Button {
        reauth = connection
      } label: {
        Text(.imports(.signInAction))
          .fontWeight(.semibold)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .tint(.orange)
    }
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private var signInSections: some View {
    let waiting = awaitingSignIn
    if !waiting.isEmpty {
      let servers = Dictionary(grouping: waiting, by: \.serverID)
      Section {
        ForEach(servers.keys.sorted(), id: \.self) { serverID in
          if let connection = connectionManager.connections[serverID] {
            signInBanner(connection, count: servers[serverID]?.count ?? 0)
          }
        }
      }
      Section {
        ForEach(waiting) { item in
          row(item)
        }
      } header: {
        Text(.imports(.sectionWaiting(waiting.count)))
      } footer: {
        Text(.imports(.signInWaitingFooter))
      }
    }
  }

  /// Whether the active server's tasks cannot be read for want of a sign-in.
  private var processingIsUnknown: Bool {
    guard let id = store.activeServerID else { return false }
    return connectionManager.needsAuth(for: id) && snapshot[.processing].isEmpty
  }

  private var list: some View {
    List(selection: $selection) {
      signInSections

      ForEach(ImportActivitySnapshot.Section.displayOrder, id: \.self) { section in
        let items = items(in: section)
        if section == .processing, processingIsUnknown, !awaitingSignIn.isEmpty {
          Section {
            Text(.imports(.signInProcessingNote))
              .font(.subheadline)
              .foregroundStyle(.secondary)
          } header: {
            Text(header(section))
          }
        } else if !items.isEmpty {
          Section {
            ForEach(items) { item in
              row(item)
            }
          } header: {
            Text(header(section))
          } footer: {
            if section
              == ImportActivitySnapshot.Section.displayOrder.last(where: {
                !snapshot[$0].isEmpty
              })
            {
              Text(.imports(.activityFooter))
            }
          }
        }
      }
    }
  }

  /// The selected drafts of the active server, which is whose elements the
  /// edit sheets offer.
  private var selectedDrafts: [UUID] {
    snapshot[.drafts]
      .filter { selection.contains($0.id) && $0.serverID == store.activeServerID }
      .compactMap(\.pending?.id)
  }

  private var dismissable: [ImportActivityItem] {
    ImportActivitySnapshot.Section.displayOrder.flatMap { snapshot[$0] }.filter(canDismiss)
  }

  var body: some View {
    ZStack {
      if !isEmpty {
        list
          .transition(.opacity)
      } else if !store.permissions.test(.view, for: .paperlessTask) {
        ContentUnavailableView(
          String(localized: .permissions(.noViewPermissionsDisplayTitle)),
          systemImage: "lock.fill",
          description: Text(.permissions(.noViewPermissionsTasks)))
      } else {
        ContentUnavailableView(
          String(localized: .imports(.activityEmptyTitle)),
          systemImage: "tray",
          description: Text(.imports(.activityEmptyDescription)))
      }
    }
    .animation(.default, value: snapshot)
    .animation(.default, value: editMode)
    .sheet(item: $reauth) { stored in
      ReauthSheet(stored: stored)
    }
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

      if editMode == .active, !selectedDrafts.isEmpty {
        ToolbarItem(placement: .bottomBar) {
          Button(String(localized: .imports(.bulkTitleDrafts(selectedDrafts.count)))) {
            edit(selectedDrafts)
            editMode = .inactive
            selection = []
          }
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
