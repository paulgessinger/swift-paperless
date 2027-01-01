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
  @Environment(\.importQueue) private var queue
  @EnvironmentObject private var errorController: ErrorController

  /// Opens imports of the active server in their form, on top of the list.
  private func edit(_ ids: [UUID]) {
    guard let queue else { return }
    Task {
      do {
        if let presentation = try await ImportEditPresentation.editing(
          ids, queue: queue, store: store)
        {
          navPath.append(.importEdit(presentation))
        }
      } catch {
        Logger.shared.error("Unable to edit imports: \(error)")
        errorController.push(error: error)
      }
    }
  }

  var body: some View {
    NavigationStack(path: $navPath) {
      UploadsList(navPath: $navPath, edit: edit)
        .navigationTitle(Text(.imports(.uploadsTitle)))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: NavigationState.self) { nav in
          switch nav {
          case .detail(let document):
            DocumentDetailView(store: store, document: document, navPath: $navPath)
          case .importDetail(let id):
            ImportDetailView(importID: id, navPath: $navPath, edit: edit)
          case .importEdit(let presentation):
            ImportEditSheet(presentation, pushed: true)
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
  let edit: ([UUID]) -> Void

  @Environment(DocumentStore.self) private var store
  @Environment(ImportActivityModel.self) private var activity: ImportActivityModel?
  @Environment(ConnectionManager.self) private var connectionManager
  @Environment(RouteManager.self) private var routeManager
  @Environment(\.importQueue) private var queue
  @EnvironmentObject private var errorController: ErrorController

  @State private var selection = Set<ImportActivityItem.ID>()
  @State private var editMode: EditMode = .inactive
  /// The server whose sign-in sheet is open.
  @State private var reauth: StoredConnection?
  /// The drafts whose discarding waits for a confirmation.
  @State private var discardedGroup: ImportDraftGroup?

  private var snapshot: ImportActivitySnapshot {
    activity?.snapshot ?? ImportActivitySnapshot()
  }

  private var isEmpty: Bool {
    awaitingSignIn.isEmpty
      && ImportActivitySnapshot.Section.displayOrder.allSatisfy { items(in: $0).isEmpty }
  }

  /// The drafts that can be edited here: the edit sheets offer the active
  /// server's elements.
  private var drafts: [ImportActivityItem] {
    snapshot[.drafts].filter { $0.serverID == store.activeServerID }
  }

  /// The servers whose drafts are left out of the list, with their number.
  private var otherServers: [(connection: StoredConnection, drafts: Int)] {
    let counts = Dictionary(grouping: snapshot[.drafts], by: \.serverID).mapValues(\.count)
    return counts.compactMap { id, count in
      guard id != store.activeServerID, let connection = connectionManager.connections[id]
      else { return nil }
      return (connection, count)
    }
    .sorted { $0.connection.label < $1.connection.label }
  }

  /// Switching remounts the document screen this sheet belongs to, which then
  /// opens Uploads again.
  private func switchServer(to id: UUID) {
    routeManager.opensUploads = true
    connectionManager.setActiveConnection(id: id)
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

  /// What a swipe discards. An upload in flight is stopped on its screen,
  /// which asks first.
  private static let discardable = PendingImportRecord.State.unsent.subtracting([.uploading])

  private func canDiscard(_ item: ImportActivityItem) -> Bool {
    Self.discardable.contains(item.pending.record.state)
  }

  /// Removes finished imports from the history and acknowledges their server
  /// tasks.
  private func dismiss(_ items: [ImportActivityItem]) async {
    let items = items.filter(canDismiss)
    do {
      try await queue?.discard(items.map(\.id), in: [.consumed])
      let tasks = items.filter { $0.serverID == store.activeServerID }.compactMap(\.task?.id)
      if !tasks.isEmpty {
        try await store.acknowledge(tasks: tasks)
      }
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

  private func discard(_ ids: [UUID], in states: Set<PendingImportRecord.State>) {
    Task {
      do {
        try await queue?.discard(ids, in: states)
      } catch {
        errorController.push(error: error)
      }
    }
  }

  /// A row that opens the form of drafts, with the chevron of a navigation link.
  private func formButton(_ ids: [UUID], @ViewBuilder label: () -> some View) -> some View {
    Button {
      edit(ids)
    } label: {
      HStack {
        label()
        if editMode == .inactive {
          Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
        }
      }
    }
    .tint(.primary)
  }

  /// Drafts added together, which open in the bulk edit sheet.
  private func groupRow(_ group: ImportDraftGroup) -> some View {
    formButton(group.items.map(\.id)) {
      ImportDraftGroupRow(group: group)
    }
    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
      // Not the destructive role, which would take the row out before the
      // confirmation is answered.
      Button {
        discardedGroup = group
      } label: {
        Label(localized: .imports(.actionDiscardShort), systemImage: "trash")
      }
      .tint(.red)
    }
    // Anchored to the row it discards.
    .confirmationDialog(
      Text(String(localized: .imports(.discardGroupTitle(group.items.count)))),
      isPresented: Binding(
        get: { discardedGroup?.id == group.id }, set: { if !$0 { discardedGroup = nil } }),
      titleVisibility: .visible,
      presenting: group
    ) { group in
      Button(String(localized: .imports(.closeDiscard(group.items.count))), role: .destructive) {
        discard(group.items.map(\.id), in: [.draft])
      }
    } message: { _ in
      Text(.imports(.discardGroupMessage))
    }
  }

  /// The drafts, those added together as one row. Selecting takes them apart.
  @ViewBuilder
  private var draftRows: some View {
    if editMode == .inactive {
      ForEach(ImportDraftGroup.groups(of: drafts)) { group in
        if group.items.count > 1 {
          groupRow(group)
        } else {
          row(group.items[0])
        }
      }
    } else {
      ForEach(drafts) { row($0) }
    }
  }

  @ViewBuilder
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
    Group {
      if item.pending.record.state == .draft {
        // A draft has nothing to show but its form.
        formButton([item.id]) { content }
      } else {
        NavigationLink(value: NavigationState.importDetail(item.id)) { content }
      }
    }
    .swipeActions(edge: .trailing, allowsFullSwipe: canDismiss(item)) {
      if canDismiss(item) {
        Button {
          Task { await dismiss([item]) }
        } label: {
          Label(localized: .tasks(.acknowledge), systemImage: "checkmark")
        }
      } else if canDiscard(item) {
        Button(role: .destructive) {
          discard([item.id], in: Self.discardable)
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
    switch section {
    case .needsAttention: snapshot[section].filter { $0.attention != .signIn }
    case .drafts: drafts
    default: snapshot[section]
    }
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
      // A plain string: as a resource, the server's user@host becomes a mail link.
      Text(String(localized: .imports(.signInBannerMessage(count, connection.label))))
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

  private var list: some View {
    List(selection: $selection) {
      signInSections

      ForEach(ImportActivitySnapshot.Section.displayOrder, id: \.self) { section in
        let items = items(in: section)
        if !items.isEmpty {
          Section {
            if section == .drafts {
              draftRows
            } else {
              ForEach(items) { row($0) }
            }
          } header: {
            Text(header(section))
          } footer: {
            if section == .recent {
              Text(.imports(.uploadsFooter))
            }
          }
        }

        if section == .drafts, !otherServers.isEmpty {
          Section {
            ForEach(otherServers, id: \.connection.id) { server in
              OtherServerDraftsRow(server: server.connection.label, drafts: server.drafts) {
                switchServer(to: server.connection.id)
              }
            }
            .selectionDisabled()
          } header: {
            Text(.imports(.sectionOtherServers))
          }
        }
      }
    }
  }

  private var selectedDrafts: [UUID] {
    drafts.map(\.id).filter(selection.contains)
  }

  private var dismissable: [ImportActivityItem] {
    ImportActivitySnapshot.Section.displayOrder.flatMap { snapshot[$0] }.filter(canDismiss)
  }

  var body: some View {
    ZStack {
      if !isEmpty || !otherServers.isEmpty {
        list
          .transition(.opacity)
      }
      if isEmpty {
        ContentUnavailableView(
          String(localized: .imports(.uploadsEmptyTitle)),
          systemImage: "tray",
          description: Text(.imports(.uploadsEmptyDescription))
        )
        // The list behind it may offer other servers.
        .allowsHitTesting(false)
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
      try? await activity?.refresh()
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

/// A server other than the active one that has drafts, with a button that
/// switches to it.
private struct OtherServerDraftsRow: View {
  let server: String
  let drafts: Int
  let onSwitch: () -> Void

  @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 26

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: "server.rack")
        .font(.title3)
        .foregroundStyle(.secondary)
        .frame(width: symbolWidth)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 3) {
        Text(.imports(.draftsCount(drafts)))
          .fontWeight(.semibold)
          .foregroundStyle(Color.primary)
        Text(server)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)

      Button(action: onSwitch) {
        Text(.imports(.actionSwitchServer))
          .font(.subheadline.weight(.semibold))
      }
      .buttonStyle(.bordered)
      .buttonBorderShape(.capsule)
    }
  }
}
