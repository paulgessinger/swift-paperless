//
//  DocumentList.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 16.07.23.
//

import AppShared
import AppViews
import DataModel
import Foundation
import Networking
import Nuke
import Persistence
import SwiftUI
import os

extension Document {
  /// A throwaway document used only to render a redacted skeleton row for a
  /// `DocumentEntry.skeleton` (the real object isn't cached). Never stored; the
  /// redaction hides the placeholder text.
  fileprivate static func skeletonPlaceholder(id: UInt) -> Document {
    // Deliberately unlocalized: `.redacted(reason: .placeholder)` masks the text
    // and the date, so nothing here reaches the user. A fixed date rather than
    // `.now` because the value is re-derived on every render and no one can see
    // it anyway.
    Document(
      id: id, title: "Loading document title",
      created: Date(timeIntervalSince1970: 0), tags: [])
  }
}

struct LoadingDocumentList: View {
  @State private var documents: [Document] = []
  @State private var store = DocumentStore.preview()

  var body: some View {
    List {
      Section {
        ForEach(documents, id: \.self) { document in
          DocumentCell(document: document, store: store)
            .redacted(reason: .placeholder)
            .padding(.horizontal)
            .padding(.vertical)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .alignmentGuide(.listRowSeparatorLeading) { _ in 15 }
        }
      }
      .listSectionSeparator(.hidden)
    }
    .listStyle(.plain)
    .task {
      documents =
        (try? await PreviewRepository().documents(filter: .default).fetch(limit: 10)) ?? []
    }
  }
}

struct DocumentList: View {
  var store: DocumentStore
  var onSelect: (Document) -> Void
  var filterModel: FilterModel
  // iPad split-view: highlights the row matching the selected detail doc.
  // Nil on iPhone (push-based navigation needs no list-side highlight).
  var selectedDocumentID: UInt?

  @State private var viewModel: DocumentListViewModel
  /// Live per-view download progress and sync errors, observed only while the
  /// *Kept offline* list is on screen. Passed directly into each view row so
  /// download ticks do not re-evaluate `DocumentList.body` or document rows.
  @State private var viewProgress: KeptOfflineViewProgress?

  @EnvironmentObject private var errorController: ErrorController
  @Environment(\.scenePhase) private var scenePhase
  @Environment(NetworkMonitor.self) private var networkMonitor: NetworkMonitor?

  private let appSettings = AppSettings.shared

  private struct KeptOfflineStatusTaskKey: Equatable {
    let isKeptOffline: Bool
    let serverID: UUID?
  }

  /// Namespaced scroll targets so saved-view and document IDs never collide
  /// inside the shared `ScrollViewReader`.
  private enum ListScrollTarget: Hashable {
    case savedView(UInt)
    case document(UInt)
  }

  /// Whether the *Kept offline* list should show its kept saved views section.
  /// Waits for `documentsLocalView` while switching away from another query's
  /// rows so the section does not briefly appear above those rows.
  private var showsKeptOfflineViews: Bool {
    viewModel.scope == .keptOffline
      && !store.keptOfflineViewIDs.isEmpty
      && (viewModel.documentsLocalView == .keptOffline || viewModel.documents.isEmpty)
  }

  init(
    store: DocumentStore, onSelect: @escaping (Document) -> Void, filterModel: FilterModel,
    errorController: ErrorController,
    selectedDocumentID: UInt? = nil
  ) {
    self.store = store
    self.onSelect = onSelect
    self.filterModel = filterModel
    self.selectedDocumentID = selectedDocumentID
    _viewModel = State(
      initialValue: DocumentListViewModel(
        store: store,
        source: filterModel.listSource,
        errorController: errorController))
  }

  struct Cell: View {
    var store: DocumentStore
    var document: Document
    var onSelect: (Document) -> Void
    var documentDeleteConfirmation: Bool
    var viewModel: DocumentListViewModel
    var isSelected: Bool

    @EnvironmentObject private var errorController: ErrorController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.documentZoomNamespace) private var zoomNamespace

    /// Row-local so the dialog's popover anchors on this row, not the list.
    @State private var isConfirmingDelete = false

    private var userCanChange: Bool {
      store.userCanChange(document: document)
    }

    private var userCanDelete: Bool {
      store.userCanDelete(document: document)
    }

    private var canRemoveInboxTags: Bool {
      userCanChange && viewModel.hasInboxTags(document: document)
    }

    private var isRemovingInboxTags: Bool {
      viewModel.removingInboxTags.contains(document.id)
    }

    /// Reads the state when it runs: nothing in the row's own body reads it,
    /// so a toggle does not re-run that body and rebuild the row's swipe and
    /// menu actions, which drew a row closing its swipe below its place.
    private func toggleKeptOffline() {
      Task { [store, document] in
        do {
          try await store.setKeptOffline(document.id, !store.isKeptOffline(document.id))
        } catch {
          Logger.shared.error("Keeping a document offline failed: \(error)")
          errorController.push(error: error)
        }
      }
    }

    /// One label and icon in both states: a swipe action whose content
    /// changes with the state redraws its row out of place when it flips. The
    /// thumbnail's badge shows which state the document is in.
    private var keepOfflineSwipeButton: some View {
      Button {
        toggleKeptOffline()
      } label: {
        Label(String(localized: .app(.toggleOffline)), systemImage: "arrow.down.circle")
      }
    }

    private func onDeleteButtonPressed() {
      if documentDeleteConfirmation {
        isConfirmingDelete = true
      } else {
        deleteDocument()
      }
    }

    private func deleteDocument() {
      Task { [store = self.store, document = self.document] in
        do {
          try await store.deleteDocument(document)
        } catch {
          Logger.shared.error("Error deleting document: \(error)")
          errorController.push(mutationError: error)
        }
      }
    }

    var body: some View {
      DocumentCell(
        document: document, store: store, showsOfflineBadge: true,
        isRemovingInboxTags: isRemovingInboxTags
      )
      .contentShape(Rectangle())

      .padding(.horizontal)
      .padding(.vertical)
      .apply {
        if let zoomNamespace {
          $0.backport.matchedTransitionSource(id: document.id, in: zoomNamespace)
        } else {
          $0
        }
      }
      .listRowBackground(
        Group {
          if isSelected {
            // Bump opacity in dark mode so the accent tint stays
            // visible against the darker chrome of the row backdrop.
            // Rendered as the row background (not inside the cell)
            // so it stays clipped to the row during swipe actions.
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.32 : 0.15))
              .padding(.horizontal, 8)
          } else {
            Color.clear
          }
        }
      )
      .onTapGesture {
        store.preloadThumbnail(for: document)
        onSelect(document)
      }

      // The full swipe runs the first button, and that is the inbox
      // removal; with nothing to remove, it runs nothing.
      .swipeActions(edge: .leading, allowsFullSwipe: canRemoveInboxTags) {
        if canRemoveInboxTags {
          Button {
            Task { await viewModel.removeInboxTags(document: document) }
          } label: {
            Label(String(localized: .app(.tagsRemoveInboxShort)), systemImage: "tray")
          }
          .tint(.accentColor)
        }
        keepOfflineSwipeButton
          .tint(.indigo)
      }

      .swipeActions(edge: .trailing) {
        if userCanDelete {
          Button(role: documentDeleteConfirmation ? .none : .destructive) {
            onDeleteButtonPressed()
          } label: {
            Label(String(localized: .app(.delete)), systemImage: "trash")
          }
          .tint(.red)
        }
      }

      .contextMenu {
        Button {
          store.preloadThumbnail(for: document)
          onSelect(document)
        } label: {
          Label(String(localized: .app(.edit)), systemImage: "pencil")
        }

        KeepOfflineMenuButton(store: store, documentID: document.id) {
          toggleKeptOffline()
        }

        if canRemoveInboxTags {
          Button {
            Task { await viewModel.removeInboxTags(document: document) }
          } label: {
            Label(String(localized: .app(.tagsRemoveInbox)), systemImage: "tray")
          }
        }

        if userCanDelete {
          Button(role: .destructive) {
            onDeleteButtonPressed()
          } label: {
            Label(String(localized: .app(.delete)), systemImage: "trash")
          }
        }

      } preview: {
        PopupDocumentPreview(document: document)
          .environment(store)
      }

      .confirmationDialog(
        String(localized: .app(.documentDelete)), isPresented: $isConfirmingDelete
      ) {
        Button(role: .destructive) {
          deleteDocument()
        } label: {
          Text(.app(.documentDelete))
        }
        Button(role: .cancel) {
        } label: {
          Text(.app(.cancel))
        }
      } message: {
        Text(.app(.deleteDocumentName(document.title)))
      }

      .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    }
  }

  private func onReceiveEvent(event: DocumentStore.Event) {
    switch event {
    case .deleted, .changed, .changeReceived:
      // Source-of-truth: a mutation write-throughs to the DB and the document
      // observation repaints the list in place (a delete is explicitly pruned
      // out of every query_order — no FK cascade does this). Nothing to do here.
      break
    case .repositoryWillChange:
      filterModel.ready = false
      viewModel.ready = false
    case .repositoryChanged:
      Task {
        await viewModel.reload()
      }
      Task {
        filterModel.clear()
        try? await Task.sleep(for: .seconds(0.5))
        filterModel.ready = true
      }
    case .taskError(let task):
      errorController.push(
        message: String(localized: .tasks(.errorNotificationTitle)),
        details: task.localizedResult)
    }
  }

  func refresh() async {
    await viewModel.refresh(userInitiated: true)
  }

  private func retry() {
    Task {
      await viewModel.retry()
    }
  }

  /// Names the list that failed: the default list, the saved view by name, or
  /// the current filter. A saved view whose name isn't cached is worded as a
  /// filter rather than guessed at.
  private func failureTitle(incomplete: Bool) -> String {
    if case .savedView(let id) = viewModel.scope, let name = store.savedViews[id]?.name {
      return incomplete
        ? String(localized: .app(.documentListIncompleteSavedView(name)))
        : String(localized: .app(.documentListUnavailableSavedView(name)))
    }
    if viewModel.scope == .allDocuments {
      return incomplete
        ? String(localized: .app(.documentListIncomplete))
        : String(localized: .app(.documentListUnavailable))
    }
    return incomplete
      ? String(localized: .app(.documentListIncompleteFilter))
      : String(localized: .app(.documentListUnavailableFilter))
  }

  var body: some View {
    VStack {
      if !viewModel.ready {
        LoadingDocumentList()
      } else if viewModel.noPermissions {
        NoPermissionsView(for: Document.self)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
          .refreshable {
            await Task {
              await refresh()
            }.value
          }
      } else {
        let documents = viewModel.documents
        let state = viewModel.state
        switch state.content {
        case .loading:
          // Still filling (cold cache + a fill in flight, or the server reports
          // a non-empty count): don't flash "No documents" during the fill.
          LoadingDocumentList()
        case .empty where !showsKeptOfflineViews:
          Group {
            if viewModel.scope == .keptOffline {
              KeptOfflineEmptyView()
            } else {
              NoDocumentsView(filtering: filterModel.filterState.filtering)
                .equatable()
            }
          }
          .refreshable {
            await Task {
              await refresh()
            }.value
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        case .unavailable:
          // The load failed and nothing is cached: say so rather than claim
          // the query matched no documents.
          DocumentsUnavailableView(
            title: failureTitle(incomplete: false),
            message: viewModel.needsServer
              ? String(localized: .app(.documentListNeedsServer))
              : viewModel.fillErrorDescription,
            retry: retry
          )
          .refreshable {
            await Task {
              await refresh()
            }.value
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        case .documents, .empty:
          ScrollViewReader { proxy in
            List {
              if showsKeptOfflineViews {
                Section {
                  ForEach(store.keptOfflineSavedViews, id: \.id) { view in
                    KeptOfflineSavedViewRow(
                      viewID: view.id,
                      savedView: view.savedView,
                      viewProgress: viewProgress,
                      onOpen: {
                        guard let savedView = view.savedView else { return }
                        withAnimation {
                          filterModel.show(.init(savedView: savedView))
                        }
                      },
                      onStopKeeping: {
                        Task {
                          do {
                            try await store.stopKeepingOffline(savedViewID: view.id)
                          } catch {
                            Logger.shared.error("Stopping kept saved view failed: \(error)")
                            errorController.push(error: error)
                          }
                        }
                      }
                    )
                    .id(ListScrollTarget.savedView(view.id))
                  }
                } header: {
                  Text(.app(.savedViews))
                }
              }

              if !documents.isEmpty {
                Section {
                  ForEach(Array(zip(documents.indices, documents)), id: \.1.id) { idx, entry in
                    Group {
                      switch entry {
                      case .loaded(let document):
                        Cell(
                          store: store,
                          document: document,
                          onSelect: onSelect,
                          documentDeleteConfirmation: appSettings.documentDeleteConfirmation,
                          viewModel: viewModel,
                          isSelected: document.id == selectedDocumentID
                        )
                      case .skeleton(let id):
                        // Membership is known but the object isn't cached yet
                        // (offline, or pending the next delta). A non-interactive
                        // redacted placeholder. `listRowInsets` matches what
                        // `Cell` sets on the loaded branch — without it a skeleton
                        // keeps List's default insets *on top of* its own padding
                        // and sits visibly narrower than its neighbours, which is
                        // the normal state of a list mid-fill.
                        DocumentCell(document: .skeletonPlaceholder(id: id), store: store)
                          .padding(.horizontal)
                          .padding(.vertical)
                          .redacted(reason: .placeholder)
                          .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                      }
                    }
                    .id(ListScrollTarget.document(entry.id))

                    .alignmentGuide(.listRowSeparatorLeading) { _ in 15 }

                    .task {
                      // Pure local windowing: grow the observed prefix. No network.
                      viewModel.fetchMoreIfNeeded(currentIndex: idx)
                    }
                  }
                } header: {
                  if showsKeptOfflineViews {
                    Text(.app(.documents))
                  }
                }
                .listSectionSeparator(showsKeptOfflineViews ? .automatic : .hidden)
              }
            }
            .listStyle(.plain)
            // A switch to or from a local view keeps the other list's scroll
            // offset otherwise.
            .onChange(of: viewModel.documentsLocalView) {
              let target: ListScrollTarget? =
                if showsKeptOfflineViews, let firstView = store.keptOfflineSavedViews.first {
                  .savedView(firstView.id)
                } else if let firstDoc = viewModel.documents.first {
                  .document(firstDoc.id)
                } else {
                  nil
                }
              guard let target else { return }
              withAnimation {
                proxy.scrollTo(target, anchor: .top)
              }
            }
            // Pinned below the filter bar: the rows scroll under it, so the
            // notice stays in view however far down the truncated list goes.
            .safeAreaInset(edge: .top, spacing: 0) {
              if state.isIncomplete {
                IncompleteDocumentsBanner(
                  title: failureTitle(incomplete: true),
                  error: viewModel.fillFailure,
                  retry: retry
                )
                .transition(.move(edge: .top).combined(with: .opacity))
              }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
              DocumentCountPill(total: viewModel.totalCount)
            }
            // Scroll the selected row into view on iPad when selection
            // changes externally (e.g., from a deep link). `initial: true`
            // catches the freshly-mounted case where selectedDocumentID was
            // set before the list rendered.
            .onChange(of: selectedDocumentID, initial: true) { _, id in
              guard let id else { return }
              withAnimation {
                proxy.scrollTo(ListScrollTarget.document(id), anchor: .center)
              }
            }
          }
        }
      }
    }
    // Outside the switch over the content: the banner stays put while a refresh
    // or a filter change swaps rows, placeholders and the empty state below it.
    .safeAreaInset(edge: .top, spacing: 0) {
      if viewModel.ready, let localAnswer = viewModel.localAnswer {
        LocalAnswerBanner(
          status: localAnswer, isRetrying: viewModel.isRetrying, retry: retry
        )
        .transition(.move(edge: .top).combined(with: .opacity))
      }
    }
    // The filter bar follows the rows on screen, not the filter: see
    // `FilterModel.displayedLocalView`.
    .onChange(of: viewModel.documentsLocalView) { _, localView in
      withAnimation {
        filterModel.displayedLocalView = localView
      }
    }
    .animation(.default, value: viewModel.ready)
    .animation(.default, value: viewModel.noPermissions)
    .animation(.default, value: viewModel.state)
    .animation(.default, value: viewModel.localAnswer)

    .onChange(of: filterModel.listSource) { _, source in
      Task {
        await viewModel.refresh(source: source)
      }
    }

    .onChange(of: viewModel.isFetching) { _, fetching in
      filterModel.isFetching = fetching
    }

    // A failed load otherwise stays on screen until the user retries, even once
    // the server answers again.
    .onChange(of: scenePhase) { _, phase in
      guard phase == .active else { return }
      Task { await viewModel.retryIfFailed() }
    }
    .onChange(of: networkMonitor?.isOnline) { _, online in
      guard online == true else { return }
      Task { await viewModel.retryIfFailed() }
    }
    .onChange(of: networkMonitor?.cost) { _, _ in
      Task { await viewModel.retryIfFailed() }
    }
    .onChange(of: networkMonitor?.routeChangeCount) { _, _ in
      Task { await viewModel.retryIfFailed() }
    }

    // A server can become reachable with no route change to observe, so a failed
    // load also retries on a timer after the app becomes active. Keyed on the
    // scene phase alone: a failure clearing and recurring mid-retry must not
    // restart the schedule, or a failing query would be refetched forever.
    .task(id: scenePhase == .active) {
      guard scenePhase == .active else { return }
      for seconds in [3, 6, 12, 24, 48] {
        guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
        await viewModel.retryIfFailed()
        if !store.syncFailures.isEmpty { try? await store.sync() }
      }
    }

    // @TODO: Re-evaluate if we want an animation here
    .animation(.default, value: viewModel.documents)

    .refreshable {
      await Task {
        await refresh()
      }.value
    }

    .task {
      await viewModel.load()
    }

    .task(
      id: KeptOfflineStatusTaskKey(
        isKeptOffline: viewModel.scope == .keptOffline, serverID: store.activeServerID)
    ) {
      viewProgress = viewModel.scope == .keptOffline ? store.makeKeptOfflineViewProgress() : nil
    }

    .onAppear {
      viewModel.noteAppeared()
    }

    .onEvent(from: store.events, perform: onReceiveEvent)
  }
}

/// "Keep offline" or "Stop keeping offline", reading the state itself so
/// the row it sits in does not depend on it. Notes the keeping saved view(s)
/// when one or more kept views already keep the document on the device.
private struct KeepOfflineMenuButton: View {
  let store: DocumentStore
  let documentID: UInt
  let action: () -> Void

  var body: some View {
    let kept = store.isKeptOffline(documentID)
    let keptByView = store.keptOfflineBySavedViewsDescription(for: documentID)
    Button(action: action) {
      if let keptByView {
        Text(kept ? .app(.stopKeepingOffline) : .app(.keepOffline))
        Text(keptByView)
        Image(systemName: kept ? "arrow.down.circle.fill" : "arrow.down.circle")
      } else if kept {
        Label(
          String(localized: .app(.stopKeepingOffline)), systemImage: "arrow.down.circle.fill")
      } else {
        Label(String(localized: .app(.keepOffline)), systemImage: "arrow.down.circle")
      }
    }
  }
}

/// One kept saved view in the *Kept offline* list: opens the view on tap and
/// lets the user stop keeping it via swipe or context menu. Reads its live
/// progress from `viewProgress` so download ticks only invalidate this row.
private struct KeptOfflineSavedViewRow: View {
  let viewID: UInt
  let savedView: SavedView?
  let viewProgress: KeptOfflineViewProgress?
  let onOpen: () -> Void
  let onStopKeeping: () -> Void

  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  private var title: String {
    savedView?.name ?? String(localized: .settings(.offlineSyncKeptOfflineUnknownView))
  }

  private var progress: LibraryFileProgress? {
    viewProgress?.progressByView?[viewID]
  }

  private var syncError: QuerySyncError? {
    savedView.flatMap { viewProgress?.syncError(for: $0) }
  }

  private var progressText: String? {
    guard let progress else { return nil }
    return String(
      localized: .settings(
        .offlineSyncKeptOfflineFiles(
          progress.downloadedFiles.formatted(),
          progress.totalDocuments.formatted(),
          progress.downloadedBytes.formatted(.byteCount(style: .file)))))
  }

  private var accessibilityValueText: String {
    var parts: [String] = []
    if let progress {
      parts.append(
        String(
          localized: .app(
            .keptOfflineSavedViewProgressAccessibility(
              progress.downloadedFiles,
              progress.totalDocuments,
              progress.downloadedBytes.formatted(.byteCount(style: .file))))))
    }
    if let syncError {
      parts.append(syncError.message)
    }
    return parts.joined(separator: ", ")
  }

  var body: some View {
    Button(action: onOpen) {
      HStack(spacing: 12) {
        Image(systemName: "arrow.down.circle.fill")
          .symbolRenderingMode(.palette)
          .foregroundStyle(.white, Color.indigo)
          .font(.title2)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.body)
            .foregroundStyle(.primary)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

          if let progressText {
            Text(progressText)
              .font(.caption)
              .foregroundStyle(.secondary)
              .monospacedDigit()
          }

          if let syncError {
            Label(syncError.message, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.orange)
              .lineLimit(2)
          }
        }

        Spacer(minLength: 8)

        if savedView != nil {
          Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
        }
      }
      .padding(.vertical, 4)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(savedView == nil)
    .accessibilityLabel(title)
    .accessibilityValue(accessibilityValueText)
    .swipeActions(edge: .trailing) {
      Button(role: .destructive, action: onStopKeeping) {
        Label(
          String(localized: .app(.stopKeepingSavedViewOffline)),
          systemImage: "arrow.down.circle")
      }
    }
    .contextMenu {
      Button(role: .destructive, action: onStopKeeping) {
        Label(
          String(localized: .app(.stopKeepingSavedViewOffline)),
          systemImage: "arrow.down.circle")
      }
    }
  }
}

/// The *Kept offline* list with no members: says how to add one.
private struct KeptOfflineEmptyView: View {
  var body: some View {
    ScrollView(.vertical) {
      ContentUnavailableView {
        Label(String(localized: .app(.keptOfflineEmptyTitle)), systemImage: "arrow.down.circle")
      } description: {
        Text(.app(.keptOfflineEmptyMessage))
      }
      .padding(.top, 40)
    }
  }
}

private struct NoDocumentsView: View, Equatable {
  var filtering: Bool

  // Workaround to make SwiftUI call the == func to skip rerendering this view
  @State private var dummy = 5

  var body: some View {
    ScrollView(.vertical) {
      ContentUnavailableView {
        Label(String(localized: .app(.noDocuments)), systemImage: "tray.fill")
      } description: {
        if filtering {
          Text(.app(.noDocumentsDescriptionFilter))
        }
      }

      .padding(.top, 40)
    }
  }

  nonisolated
    static func == (_: NoDocumentsView, _: NoDocumentsView) -> Bool
  {
    true
  }
}

/// The list's load-failure state: shown instead of `NoDocumentsView` when the
/// query couldn't be loaded and nothing is cached, so a failure never reads as
/// "no matching documents".
private struct DocumentsUnavailableView: View {
  var title: String
  var message: String?
  var retry: () -> Void

  var body: some View {
    ScrollView(.vertical) {
      ContentUnavailableView {
        Label(title, systemImage: "exclamationmark.triangle")
      } description: {
        if let message {
          Text(message)
        }
      } actions: {
        Button(String(localized: .app(.documentListRetry)), action: retry)
          .buttonStyle(.bordered)
      }
      .padding(.top, 40)
    }
  }
}

/// Above rows from a truncated cache whose fill failed: the documents shown are
/// not the whole answer.
///
/// Says the rows come from the documents stored on the device: while the
/// server's answer is still loading, or because the server can't be reached.
private struct LocalAnswerBanner: View {
  var status: LocalAnswerStatus
  var isRetrying: Bool
  var retry: () -> Void

  private var title: LocalizedStringResource {
    switch status {
    case .updating: .app(.documentListLocalUpdating)
    case .offline: .app(.documentListLocalOffline)
    }
  }

  private var detail: LocalizedStringResource {
    switch status {
    case .updating: .app(.documentListLocalUpdatingDetail)
    case .offline: .app(.documentListLocalOfflineDetail)
    }
  }

  var body: some View {
    HStack(spacing: 12) {
      ZStack {
        switch status {
        case .updating:
          ProgressView()
        case .offline:
          Image(systemName: "wifi.slash")
            .foregroundStyle(.secondary)
        }
      }
      // One width for both, so the text doesn't move when the status changes.
      .frame(width: 24)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline)
          .fontWeight(.semibold)
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      if status == .offline {
        Button(action: retry) {
          // Hidden rather than replaced, so the button keeps its size.
          Text(.app(.documentListRetry))
            .opacity(isRetrying ? 0 : 1)
            .overlay {
              if isRetrying { ProgressView().controlSize(.small) }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(isRetrying)
      }
    }
    .padding(12)
    // Rows scroll under the inset.
    .backport.glassEffect(
      .regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous),
      orFill: .regularMaterial
    )
    .accessibilityElement(children: .contain)
    .padding(.horizontal)
    .padding(.vertical, 6)
  }
}

/// Pinned over the list, so it keeps one height whatever the error says: only
/// the error's headline shows, and tapping it opens the full text in the same
/// alert an error toast's details open.
private struct IncompleteDocumentsBanner: View {
  var title: String
  var error: (any DisplayableError)?
  var retry: () -> Void

  @State private var detail: (any DisplayableError)?

  private var summary: some View {
    HStack(spacing: 12) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline)
          .fontWeight(.semibold)
        if let error {
          HStack(spacing: 4) {
            Text(error.message)
              .lineLimit(1)
            if error.details != nil {
              Image(systemName: "info.circle")
            }
          }
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 0)
    }
    .contentShape(Rectangle())
  }

  var body: some View {
    HStack(spacing: 12) {
      if let error, error.details != nil {
        Button {
          detail = error
        } label: {
          summary
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(.app(.errorAlertTapForDetails)))
      } else {
        summary
      }
      Button(String(localized: .app(.documentListRetry)), action: retry)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
    .padding(12)
    .background(
      Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous)
    )
    // Rows scroll under the inset, so the tint alone would let them show through.
    .backport.glassEffect(
      .regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous),
      orFill: .regularMaterial
    )
    // Two separate targets: the details and Retry.
    .accessibilityElement(children: .contain)
    .padding(.horizontal)
    .padding(.vertical, 6)
    .alert(
      unwrapping: $detail,
      title: { Text($0.message) },
      actions: { ErrorAlertActions(for: $0) },
      message: { detail in
        if let details = detail.details {
          Text(details)
        }
      })
  }
}

private struct DocumentCountPill: View {
  let total: UInt?

  var body: some View {
    if let total, total > 0 {
      Text(.app(.documentCountIndicator(Int(total))))
        .font(.caption2.monospacedDigit())
        .fontWeight(.semibold)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .backport.glassEffect(
          .regular, in: Capsule(), orFill: .ultraThinMaterial
        )
        .contentTransition(.numericText())
        .animation(.default, value: total)
    }
  }
}

private struct NoPermissionsViewDocument: View {
  var body: some View {
    ScrollView(.vertical) {
      ContentUnavailableView {
        Label(String(localized: .app(.requestErrorForbidden)), systemImage: "lock.fill")
      } description: {
        Text(.app(.documentsNoPermissionsDescription))
      }
      .padding(.top, 40)
    }
  }
}

// - MARK: Previews

#Preview("NoDocumentsView") {
  NoDocumentsView(filtering: true)
}

#Preview("Incomplete list") {
  // The real list over a fill that loses the connection after its first page:
  // a truncated cache plus a failed fill, which is what shows the banner.
  @Previewable @State var store = DocumentStore.preview(PreviewRepository(failDocumentsAfter: 8))
  @Previewable @StateObject var errorController = ErrorController()
  @Previewable @State var filterModel = FilterModel()
  @Previewable @State var connectionManager = ConnectionManager(
    database: try! Database.inMemory())

  // Hosted like `DocumentView.compactBody`, so the banner sits under the filter bar.
  NavigationStack {
    DocumentList(
      store: store, onSelect: { _ in }, filterModel: filterModel,
      errorController: errorController
    )
    .apply {
      if #available(iOS 26.0, *) {
        $0.scrollEdgeEffectHidden(true, for: .top)
      } else {
        $0
      }
    }
    .safeAreaInset(edge: .top) {
      if #available(iOS 26.0, *) {
        FilterAssembly(filterModel: filterModel)
      } else {
        FilterAssemblyiOS18(filterModel: filterModel)
      }
    }
    .toolbarBackground(.hidden, for: .navigationBar)
    .navigationTitle("Documents")
    .navigationBarTitleDisplayMode(.inline)
  }
  .environment(store)
  .environmentObject(errorController)
  .environment(connectionManager)
  .environment(filterModel)
  .environment(RouteManager())
}
