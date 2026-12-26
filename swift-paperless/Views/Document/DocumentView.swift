//
//  DocumentView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 13.02.23.
//

import AppShared
import AppViews
import Combine
import Common
import DataModel
import Networking
import Nuke
import Persistence
import PhotosUI
import SwiftUI
import os

enum NavigationState: Equatable, Hashable, Identifiable {
  case root
  case detail(document: Document)
  case tasks
  case task(_: PaperlessTask)

  var id: UInt {
    switch self {
    case .root: 1
    case .detail: 2
    case .tasks: 4
    case .task: 5
    }
  }
}

extension NavigationPath {
  mutating func popToRoot() {
    removeLast(count)
  }
}

// iPad-only: drives the saved-view sidebar selection.
enum SidebarSelection: Hashable {
  case allDocuments
  case keptOffline
  case savedView(UInt)
}

struct DocumentNotFoundError: DisplayableError {
  let id: UInt
  let connection: StoredConnection

  var message: String {
    String(localized: .app(.urlCallbackDocumentNotFoundTitle))
  }
  var details: String? {
    String(localized: .app(.urlCallbackDocumentNotFound(id, connection.label)))
  }
}

@MainActor
struct DocumentView: View {
  @Environment(DocumentStore.self) private var store
  @Environment(ConnectionManager.self) private var connectionManager
  @EnvironmentObject private var errorController: ErrorController
  @Environment(RouteManager.self) private var routeManager
  @Environment(NetworkMonitor.self) private var networkMonitor
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @State private var filterModel = FilterModel()

  // MARK: State

  // The open document for both layouts: pushed when compact, the detail
  // column's selection when regular. One source, so a size class change
  // (folding iPhone Duo) keeps the same document open.
  @State private var navPath: [NavigationState] = []

  @AppStorage(DocumentDetailCoverSwitch.storageKey)
  private var detailAsCover = DocumentDetailCoverSwitch.defaultValue
  @Namespace private var documentZoomNamespace

  /// The edits to the open document and to those opened from it, in both
  /// layouts. ``select(_:)`` starts a new one.
  @State private var editSession = DocumentEditSession(collectsEdits: true)

  /// Something that closes the open document, held back until the user decides
  /// about its unsaved edits.
  private struct HeldAction {
    let run: () -> Void
  }
  @State private var heldAction: HeldAction?

  private var hasUnsavedEdits: Bool {
    !navPath.isEmpty && (editSession.hasUnsavedChanges || editSession.isSaving)
  }

  /// Whether the regular layout is on screen. State, because the sheet's binding
  /// would read an outdated size class from the environment.
  @State private var showsSplitView = false

  /// The sheet's own document on compact width; clearing it closes the sheet.
  /// Documents opened from it follow in `navPath` and are pushed in the sheet.
  private var coverDocument: Binding<Document?> {
    Binding(
      get: {
        guard detailAsCover, horizontalSizeClass != .regular,
          case .detail(let document) = navPath.first
        else { return nil }
        return document
      },
      set: {
        // Dismissing the sheet for the split view also ends up here, and must
        // keep the document open.
        if $0 == nil, !showsSplitView { navPath = [] }
      })
  }

  private var selectedDocument: Document? {
    navPath.compactMap { if case .detail(let document) = $0 { document } else { nil } }.last
  }

  /// Opens a document in place of the open one, whose unsaved edits are dropped.
  private func select(_ document: Document) {
    guard document.id != selectedDocument?.id else { return }
    editSession = DocumentEditSession(collectsEdits: true)
    navPath = [.detail(document: document)]
  }

  /// Runs an action that closes the open document once its edits are saved or
  /// discarded. A running save is waited for; if it fails, the document stays.
  private func resolvingEdits(then action: @escaping () -> Void) {
    guard hasUnsavedEdits else { return action() }
    guard editSession.isSaving else {
      heldAction = HeldAction(run: action)
      return
    }
    Task {
      // Whoever started the save reports its failure.
      try? await editSession.save(in: store)
      if hasUnsavedEdits { routeManager.pendingRoute = nil } else { action() }
    }
  }

  @ViewBuilder
  private func unsavedEditsActions(_ held: HeldAction) -> some View {
    Button(String(localized: .app(.save))) {
      Task {
        if await editSession.save(in: store, reportingTo: errorController) {
          held.run()
        } else {
          routeManager.pendingRoute = nil
        }
      }
    }
    Button(String(localized: .app(.discardChanges)), role: .destructive) {
      editSession.discard()
      held.run()
    }
    Button(String(localized: .app(.cancel)), role: .cancel) {
      routeManager.pendingRoute = nil
    }
  }

  // iPad split-view state. Compact size class ignores these.
  @State private var sidebarSelection: SidebarSelection? = .allDocuments
  // An iPhone at regular width (iPhone Duo's inner display) has no room for
  // three columns; asking for them makes the list overlay the document.
  // Start with list and document, saved views behind the sidebar button.
  @State private var columnVisibility = Self.defaultColumnVisibility
  private static let defaultColumnVisibility: NavigationSplitViewVisibility =
    UIDevice.current.userInterfaceIdiom == .phone ? .doubleColumn : .all
  // The user's last column choice, restored after a trip through compact.
  @State private var regularColumnVisibility = Self.defaultColumnVisibility

  @State private var showFileImporter = false
  @State private var isDocumentScannerAvailable = false
  @State private var isDataScannerAvailable = false
  @State private var showDocumentScanner = false
  @State private var showNetworkScanner = false
  @State private var showCreateModal = false

  @StateObject private var importModel = DocumentImportModel()
  /// What a successful upload from the create sheet counts as.
  @State private var uploadFeature: TelemetryFeature?
  /// Whether the open create sheet has uploaded anything.
  @State private var uploadedInCreateSheet = false
  /// Bumped when a create sheet that uploaded closes; may ask for a review.
  @State private var reviewTrigger = 0

  @State private var logoutRequested = false

  @State private var showPhotosPicker = false
  @State private var selectedPhotos: [PhotosPickerItem] = []

  @State private var showDataScanner = false
  @State private var taskViewNavState: NavigationState? = nil

  /// A saved view from the sidebar waiting for the user to confirm keeping it
  /// offline.
  @State private var keepOfflineRequest: KeepOfflineRequest?
  @Binding private var showSettings: Bool

  init(showSettings: Binding<Bool>) {
    _showSettings = showSettings
  }

  /// Opens the create sheet; each document it uploads counts as `feature`.
  private func presentCreateSheet(counting feature: TelemetryFeature) {
    uploadFeature = feature
    showCreateModal = true
  }

  private func createCallback() {
    if let uploadFeature { TelemetryService.record(uploadFeature) }
    ReviewPrompt.current.recordSignificantEvent()
    uploadedInCreateSheet = true
    importModel.pop()
    if importModel.done {
      showCreateModal = false
      importModel.totalUrls = 0
    }
  }

  @ViewBuilder
  func navigationDestinations(nav: NavigationState) -> some View {
    switch nav {
    case .detail(let doc):
      DocumentDetailView(store: store, document: doc, navPath: $navPath)
    default:
      fatalError()
    }
  }

  private func handlePendingRoute() {
    guard let route = routeManager.pendingRoute else {
      return
    }

    /// Closes the scanner and the topmost document, or all open documents.
    func clear(allDocuments: Bool = false) async {
      if showDocumentScanner {
        showDocumentScanner = false
      }
      if !navPath.isEmpty {
        navPath.removeLast(allDocuments ? navPath.count : 1)
        guard (try? await Task.sleep(for: .seconds(0.5))) != nil else {
          return
        }
      }
    }

    Task {
      switch route.action {
      case .scan:
        routeManager.pendingRoute = nil
        Logger.shared.info("Opening document scanner from URL ")
        guard coverDocument.wrappedValue == nil || !hasUnsavedEdits else {
          errorController.push(
            message: String(localized: .app(.documentEditsUnsaved)),
            details: String(localized: .app(.documentEditsResolveFirst)))
          return
        }
        resolvingEdits {
          Task {
            await clear(allDocuments: true)
            showDocumentScanner = true
          }
        }
      case .document(let id, _):
        Logger.shared.info("Opening document id \(id) from URL")
        do {

          guard case .document(let reqId, _) = route.action else { return }

          // Check if currently open id is the one that's requested
          if selectedDocument?.id == reqId { return }

          guard let document = try await store.document(id: id) else {
            Logger.shared.error("Document with id \(id) was not found")
            // Cleared, so that asking for the same document again is a change.
            routeManager.pendingRoute = nil
            if let connId = connectionManager.activeConnectionId,
              let connection = connectionManager.connections[connId]
            {
              errorController.push(error: DocumentNotFoundError(id: id, connection: connection))
            }
            return
          }

          store.preloadThumbnail(for: document)
          if horizontalSizeClass == .regular {
            resolvingEdits { select(document) }
          } else if hasUnsavedEdits {
            // On top of the edited document, which stays open.
            navPath.append(.detail(document: document))
          } else {
            await clear()
            if navPath.isEmpty {
              select(document)
            } else {
              navPath.append(.detail(document: document))
            }
          }
        } catch {
          Logger.shared.error("Error opening document from route: \(error)")
          routeManager.pendingRoute = nil
          errorController.push(error: error)
        }
      case .setFilter(let filter):
        routeManager.pendingRoute = nil
        Logger.shared.info("Setting filter from route")
        do {
          try applyRouteFilter(filter)
        } catch {
          errorController.push(error: error)
        }
      case .clearFilter:
        routeManager.pendingRoute = nil
        Logger.shared.info("Clearing filter in filter from route")
        filterModel.clear()

      default:
        break
      }
    }
  }

  private func applyRouteFilter(_ filter: Route.DeepLinkFilter) throws {
    var state = filterModel.filterState

    if let tags = filter.tags {
      state.tags = tags
    }
    if let correspondent = filter.correspondent {
      state.correspondent = correspondent
    }
    if let documentType = filter.documentType {
      state.documentType = documentType
    }
    if let storagePath = filter.storagePath {
      state.storagePath = storagePath
    }
    if let owner = filter.owner {
      state.owner = owner
    }
    if let searchText = filter.searchText {
      state.searchText = searchText
    }
    if let searchMode = filter.searchMode {
      state.searchMode = searchMode
    }
    if let asn = filter.asn {
      state.asn = asn
    }
    if let dateCreated = filter.dateCreated {
      try applyDateArgument(dateCreated, to: &state.date.created)
    }
    if let dateAdded = filter.dateAdded {
      try applyDateArgument(dateAdded, to: &state.date.added)
    }
    if let dateModified = filter.dateModified {
      if !store.repository.supports(feature: .dateFilterModified) {
        throw Route.ParseError.unsupportedModifiedDateFilter
      }
      try applyDateArgument(dateModified, to: &state.date.modified)
    }
    if let sortField = filter.sortField {
      state.sortField = sortField
    }
    if let sortOrder = filter.sortOrder {
      state.sortOrder = sortOrder
    }

    filterModel.show(state)
  }

  private func applyDateArgument(
    _ argument: FilterState.DateFilter.Argument,
    to target: inout FilterState.DateFilter.Argument
  ) throws {
    if case .range(let range) = argument,
      !store.repository.supports(feature: .dateFilterPreviousIntervals)
    {
      switch range {
      case .previousWeek, .previousMonth, .previousQuarter, .previousYear:
        throw Route.ParseError.unsupportedPreviousIntervalDateFilter
      default:
        break
      }
    }

    target = argument
  }

  private var savedViewNavigationTitle: String {
    if filterModel.localView == .keptOffline {
      return String(localized: .app(.keptOffline))
    }
    guard let id = filterModel.filterState.savedView else {
      // No saved view active
      return String(localized: .app(.documents))
    }
    guard let savedView = store.savedViews[id] else {
      // Not necessarily an error, might be still loading
      return String(localized: .app(.documents))
    }
    if filterModel.filterState.isModified(from: savedView) {
      return String(localized: .app(.savedViewModified(savedView.name)))
    } else {
      return savedView.name
    }
  }

  private var createDocumentTitle: String {
    if importModel.totalUrls > 1 {
      "\(String(localized: .app(.documentAdd))) (\(importModel.remaining) / \(importModel.totalUrls))"
    } else {
      String(localized: .app(.documentAdd))
    }
  }

  @ToolbarContentBuilder
  private var trailingToolbar: some ToolbarContent {
    ToolbarItemGroup(placement: .navigationBarTrailing) {
      TaskActivityToolbar(navState: $taskViewNavState)

      Menu {
        Group {
          if isDocumentScannerAvailable {
            Button {
              showDocumentScanner = true
            } label: {
              Label(String(localized: .app(.scanDocument)), systemImage: "doc.viewfinder")
            }
          }

          // No availability probe to pair this with: whether a scanner is
          // reachable is only known once discovery runs, and discovery is what
          // raises the Local Network permission prompt. So the item is offered
          // wherever the feature is, and the prompt waits for the sheet.
          if AppFeatures.enabled(.networkScanner) {
            Button {
              showNetworkScanner = true
            } label: {
              Label(String(localized: .app(.scanNetworkDocument)), systemImage: "scanner")
            }
          }

          Button {
            TelemetryService.record(.importStarted)
            showFileImporter = true
          } label: {
            Label(
              String(localized: .app(.importDocument)), systemImage: "folder.badge.plus")
          }

          Button {
            TelemetryService.record(.importStarted)
            showPhotosPicker = true
          } label: {
            Label(String(localized: .app(.importPhotos)), systemImage: "photo")
          }

        }
        .disabled(!store.permissions.test(.add, for: .document))

      } label: {
        Label(String(localized: .app(.add)), systemImage: "plus")
      }
      .tint(.accentColor)
    }
  }

  @ToolbarContentBuilder
  private var leadingToolbar: some ToolbarContent {
    ToolbarItemGroup(placement: .navigationBarLeading) {
      Menu {

        // The settings can switch the server too, which closes the document.
        Button {
          resolvingEdits { showSettings = true }
        } label: {
          Label(String(localized: .settings(.title)), systemImage: "gear")
        }

        ConnectionQuickChangeMenu()
          .disabled(hasUnsavedEdits)

        // On iPad the ASN scanner moves into this menu — the leading
        // toolbar gets crowded next to the sidebar-toggle button when
        // the sidebar is collapsed, and there's no good place for a
        // separate ASN button.
        if horizontalSizeClass == .regular, isDataScannerAvailable {
          Button {
            showDataScanner = true
          } label: {
            Label(
              String(localized: .app(.toolbarAsnButton)),
              systemImage: "number.circle"
            )
          }
        }

        #if DEBUG
          Section("Debug") {
            Button("Trigger error without details") {
              errorController.push(message: "An error")
            }
            Button("Trigger error with details") {
              errorController.push(message: "An error", details: "Some details")
            }

            Button("Trigger many errors") {
              for i in 0..<10 {
                errorController.push(
                  message: "Error no \(i)", details: i % 2 == 0 ? "Some details" : nil)
              }
            }

            if let id = connectionManager.activeConnectionId {
              Button("Mark connection needs re-auth") {
                connectionManager.markNeedsAuth(for: id)
              }
            }

            Button(networkMonitor.debugForceOffline ? "Stop forcing offline" : "Force offline") {
              networkMonitor.debugForceOffline.toggle()
            }
          }
        #endif

        Divider()

        Button {
          resolvingEdits { logoutRequested = true }
        } label: {
          Label(
            String(localized: .app(.logout)),
            systemImage: "rectangle.portrait.and.arrow.right"
          )
          .foregroundStyle(.red)
        }

      } label: {
        Label(String(localized: .app(.detailsMenuLabel)), systemImage: "ellipsis.circle")
          .labelStyle(.iconOnly)
      }
      .tint(.accentColor)

      .confirmationDialog(
        String(localized: .app(.confirmationPromptTitle)), isPresented: $logoutRequested,
        titleVisibility: .visible
      ) {
        Button(String(localized: .app(.logout)), role: .destructive) {
          connectionManager.logout(animated: true)
        }
      }

      if isDataScannerAvailable, horizontalSizeClass != .regular {
        Button {
          showDataScanner = true
        } label: {
          Label(String(localized: .app(.toolbarAsnButton)), systemImage: "number.circle")
        }
        .tint(.accentColor)
      }
    }
  }

  @ViewBuilder
  private var titleMenu: some View {
    if !store.savedViews.isEmpty || filterModel.localView != nil {
      Button {
        withAnimation {
          filterModel.clear()
        }
      } label: {
        Text(.app(.allDocuments))
      }
    }

    if store.canKeepOffline, filterModel.localView != .keptOffline {
      Button {
        withAnimation {
          filterModel.localView = .keptOffline
        }
      } label: {
        Label(String(localized: .app(.keptOffline)), systemImage: "arrow.down.circle")
      }
    }

    Section(String(localized: .app(.savedViews))) {
      if store.permissions.test(.view, for: .savedView) {
        if !store.savedViews.isEmpty {
          ForEach(
            store.savedViews.map(\.value).sorted { $0.name < $1.name }.filter {
              filterModel.localView != nil || $0.id != filterModel.filterState.savedView
            }, id: \.id
          ) { savedView in
            Button {
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                withAnimation {
                  filterModel.show(.init(savedView: savedView))
                }
              }
            } label: {
              if store.isKeptOffline(savedView: savedView.id) {
                Label(savedView.name, systemImage: "arrow.down.circle.fill")
              } else {
                Text(savedView.name)
              }
            }
          }
        } else {
          Text(.app(.noSavedViews))
        }
      } else {
        Text(.permissions(.noViewPermissionsSavedViews))
      }
    }
  }

  // MARK: Filter assembly (shared compact + regular)

  /// Only the backdrop for a local view: its membership is not a server
  /// query, so there is nothing to search, filter or sort, but the list still
  /// scrolls under the title.
  @ViewBuilder
  private func filterAssemblyView(showsBackdrop: Bool) -> some View {
    if filterModel.displayedLocalView == nil {
      if #available(iOS 26.0, *) {
        FilterAssembly(filterModel: filterModel, showsBackdrop: showsBackdrop)
      } else {
        FilterAssemblyiOS18(filterModel: filterModel, showsBackdrop: showsBackdrop)
      }
    } else if showsBackdrop {
      Color.clear
        .frame(height: 0)
        .background {
          if #available(iOS 26.0, *) {
            FilterAssemblyBackdrop()
          } else {
            FilterAssemblyiOS18Backdrop()
          }
        }
    }
  }

  /// The sidebar row the filter on screen stands for.
  private var sidebarTarget: SidebarSelection {
    if filterModel.localView == .keptOffline { return .keptOffline }
    return filterModel.filterState.savedView.map(SidebarSelection.savedView) ?? .allDocuments
  }

  // MARK: Compact body (iPhone / compact size class)

  @ViewBuilder
  private var compactBody: some View {
    NavigationStack(path: detailAsCover ? .constant([]) : $navPath) {
      DocumentList(
        store: store,
        onSelect: { select($0) },
        filterModel: filterModel,
        errorController: errorController
      )
      .environment(\.documentZoomNamespace, detailAsCover ? documentZoomNamespace : nil)
      .apply {
        if #available(iOS 26.0, *) {
          $0.scrollEdgeEffectHidden(true, for: .top)
        } else {
          $0
        }
      }

      .safeAreaInset(edge: .top) {
        filterAssemblyView(showsBackdrop: true)
      }

      .toolbarBackground(.hidden, for: .navigationBar)

      .navigationDestination(
        for: NavigationState.self,
        destination: navigationDestinations
      )

      // MARK: Main toolbar

      .toolbarTitleMenu {
        titleMenu
      }

      .navigationTitle(savedViewNavigationTitle)
      .navigationBarTitleDisplayMode(.inline)

      .toolbar {
        leadingToolbar
        trailingToolbar
      }
    }
    // Collapsing writes .detailOnly into the binding, so the split view would
    // come back showing only the document. iPhone Duo passes through compact
    // on every trip to the background, presumably for the outer display.
    .onAppear { columnVisibility = regularColumnVisibility }
  }

  // MARK: Regular body (iPad / regular size class)

  @ViewBuilder
  private var sidebarColumn: some View {
    List(selection: $sidebarSelection) {
      Section {
        NavigationLink(value: SidebarSelection.allDocuments) {
          Label(
            String(localized: .app(.allDocuments)),
            systemImage: "tray.full"
          )
        }
        if store.canKeepOffline {
          NavigationLink(value: SidebarSelection.keptOffline) {
            Label(String(localized: .app(.keptOffline)), systemImage: "arrow.down.circle")
          }
        }
      }

      if store.permissions.test(.view, for: .savedView) {
        Section(String(localized: .app(.savedViews))) {
          let savedViews = store.savedViews.map(\.value).sorted { $0.name < $1.name }
          if savedViews.isEmpty {
            Text(.app(.noSavedViews))
              .foregroundStyle(.secondary)
          } else {
            ForEach(savedViews, id: \.id) { sv in
              NavigationLink(value: SidebarSelection.savedView(sv.id)) {
                Label(
                  sv.name,
                  systemImage: store.isKeptOffline(savedView: sv.id)
                    ? "arrow.down.circle.fill" : "bookmark")
              }
              .contextMenu {
                KeepSavedViewOfflineButton(savedView: sv, request: $keepOfflineRequest)
              }
            }
          }
        }
      }
    }
    .navigationTitle(String(localized: .app(.documents)))
    .toolbar { leadingToolbar }
  }

  @ViewBuilder
  private var contentColumn: some View {
    DocumentList(
      store: store,
      onSelect: { document in
        guard document.id != selectedDocument?.id else { return }
        resolvingEdits { select(document) }
      },
      filterModel: filterModel,
      errorController: errorController,
      selectedDocumentID: selectedDocument?.id
    )
    .apply {
      if #available(iOS 26.0, *) {
        $0.scrollEdgeEffectHidden(true, for: .top)
      } else {
        $0
      }
    }
    .safeAreaInset(edge: .top) {
      filterAssemblyView(showsBackdrop: false)
    }
    .navigationTitle(savedViewNavigationTitle)
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(.hidden, for: .navigationBar)
    .toolbar {
      // When the sidebar is collapsed (portrait, or user-toggled), the
      // settings/logout/ASN menu becomes unreachable from the sidebar's
      // toolbar — mirror it here so it's still one tap away.
      if columnVisibility != .all {
        leadingToolbar
      }
      trailingToolbar
    }
  }

  @ViewBuilder
  private var detailColumn: some View {
    if let doc = selectedDocument {
      DocumentDetailView(store: store, document: doc, navPath: $navPath)
        .environment(\.isSplitViewDetail, true)
        .environment(detailAsCover ? editSession : nil)
        .id(doc.id)
    } else {
      ContentUnavailableView {
        Label(
          String(localized: .app(.documents)),
          systemImage: "doc.text"
        )
      }
    }
  }

  @ViewBuilder
  private var regularBody: some View {
    NavigationSplitView(columnVisibility: $columnVisibility) {
      sidebarColumn
    } content: {
      NavigationStack { contentColumn }
    } detail: {
      NavigationStack { detailColumn }
    }
    .onChange(of: sidebarSelection) { _, new in
      withAnimation {
        switch new {
        case .none, .allDocuments:
          // Only clear if there's actually something to clear — otherwise
          // the initial reverse-sync (below) ricochets back here and
          // wipes a perfectly valid restored filter.
          filterModel.localView = nil
          if filterModel.filterState != .default {
            filterModel.filterState.clear()
          }
        case .keptOffline:
          filterModel.localView = .keptOffline
        case .savedView(let id):
          // Same idempotency guard: if we're already on this saved view
          // (e.g., we just adopted it from filterState), don't reassign
          // and discard any user modifications restored from defaults.
          filterModel.localView = nil
          if filterModel.filterState.savedView != id, let sv = store.savedViews[id] {
            filterModel.filterState = .init(savedView: sv)
          }
        }
      }
    }
    // initial: true makes the sidebar adopt a saved view that was already
    // present in filterState at mount (restored from UserDefaults).
    .onChange(of: sidebarTarget, initial: true) { _, target in
      if sidebarSelection != target { sidebarSelection = target }
    }
  }

  // MARK: Main View Body

  var body: some View {
    Group {
      if horizontalSizeClass == .regular {
        regularBody
      } else {
        compactBody
      }
    }
    .onChange(of: horizontalSizeClass, initial: true) {
      showsSplitView = horizontalSizeClass == .regular
    }
    .sheet(item: coverDocument) { document in
      DocumentDetailCover(
        store: store, document: document, navPath: $navPath,
        editSession: editSession, namespace: documentZoomNamespace)
    }

    .alert(
      String(localized: .app(.documentEditsUnsaved)),
      isPresented: Binding(get: { heldAction != nil }, set: { if !$0 { heldAction = nil } }),
      presenting: heldAction,
      actions: unsavedEditsActions
    ) { _ in
      Text(.app(.documentEditsResolveFirst))
    }

    // Outside regularBody so it still runs while the split view collapses.
    // That collapse writes .detailOnly, so a user choice of it isn't kept.
    .onChange(of: columnVisibility) { _, new in
      if new != .detailOnly { regularColumnVisibility = new }
    }

    .keepSavedViewOfflineConfirmation($keepOfflineRequest)

    .fileImporter(
      isPresented: $showFileImporter,
      allowedContentTypes: [.pdf, .image],
      allowsMultipleSelection: true,
      onCompletion: { result in
        Task { @MainActor in
          switch result {
          case .success(let urls):
            showFileImporter = false
            await importModel.importFile(
              result: urls, isSecurityScoped: true, errorController: errorController)
            presentCreateSheet(counting: .importUploaded)
          case .failure(let failure):
            errorController.push(error: failure)
          }
        }
      }
    )

    // Here rather than at the button, so the scan quick action counts too.
    .onChange(of: showDocumentScanner) { _, shown in
      if shown { TelemetryService.record(.scanStarted) }
    }

    .fullScreenCover(isPresented: $showDocumentScanner) {
      DocumentScannerView(
        isPresented: $showDocumentScanner,
        onCompletion: { result in
          Task { @MainActor in
            switch result {
            case .success(let urls):
              showDocumentScanner = false
              await importModel.importFile(
                result: urls, isSecurityScoped: false, errorController: errorController)
              presentCreateSheet(counting: .scanUploaded)
            case .failure(let failure):
              errorController.push(error: failure)
            }
          }
        }
      )
      .ignoresSafeArea()
    }

    .sheet(isPresented: $showNetworkScanner) {
      NetworkScannerView { url in
        Task { @MainActor in
          await importModel.importFile(
            result: [url], isSecurityScoped: false, errorController: errorController)
          presentCreateSheet(counting: .networkScanUploaded)
        }
      }
    }

    .sheet(
      isPresented: $showCreateModal,
      onDismiss: {
        importModel.reset()
        uploadFeature = nil
        // Screenshot captures run in preview mode; sync failures mean the
        // user is likely looking at an error.
        if uploadedInCreateSheet, !connectionManager.previewMode, store.syncFailures.isEmpty {
          reviewTrigger += 1
        }
        uploadedInCreateSheet = false
      }
    ) {
      DocumentModelWrapper(
        importModel: importModel,
        callback: createCallback,
        title: createDocumentTitle
      )
      .environment(store)
      .environmentObject(errorController)
    }

    .requestReviewIfAppropriate(trigger: reviewTrigger)

    .sheet(isPresented: $showDataScanner) {
      DataScannerView(store: store)
    }

    .photosPicker(isPresented: $showPhotosPicker, selection: $selectedPhotos, matching: .images)

    .onChange(of: selectedPhotos) {
      Logger.shared.info("Photo picker returns \(selectedPhotos.count) photos")
      guard !selectedPhotos.isEmpty else {
        Logger.shared.debug("No photos, nothing to do")
        return
      }

      Task { @MainActor in
        do {
          let url = try await createPDFFrom(photos: selectedPhotos)
          Logger.shared.debug("Have PDF at \(url)")
          await importModel.importFile(
            result: [url], isSecurityScoped: false, errorController: errorController)
          selectedPhotos = []
          presentCreateSheet(counting: .importUploaded)
        } catch {
          Logger.shared.error("Got error when creating PDF from photos: \(error)")
          errorController.push(error: error)
        }
      }
    }

    .sheet(item: $taskViewNavState, content: tasksSheet)

    .onChange(of: routeManager.pendingRoute, initial: true, handlePendingRoute)

    .task {
      do {
        async let fetch: Void = store.sync()

        (isDataScannerAvailable, isDocumentScannerAvailable) = await (
          DataScannerView.isAvailable, DocumentScannerView.isAvailable
        )

        try await fetch
      } catch {
        errorController.push(error: error)
      }
    }

    .environment(filterModel)
  }

  private func tasksSheet(state: NavigationState) -> some View {
    var navPath = [NavigationState]()
    switch state {
    case .task:
      navPath.append(state)
    case .tasks:
      break
    default:
      fatalError("Invalid task view navigation state pushed")
    }
    return TasksView(navPath: navPath)
      .environment(store)
      .environmentObject(errorController)
  }
}

// - MARK: Previews

#Preview("DocumentView") {
  @Previewable @State var store = DocumentStore.preview()
  @Previewable @StateObject var errorController = ErrorController()
  @Previewable @State var connectionManager = ConnectionManager(
    database: try! Database.inMemory())
  @Previewable @State var networkMonitor = NetworkMonitor()
  @Previewable @State var showSettings = false

  DocumentView(showSettings: $showSettings)
    .environment(store)
    .environmentObject(errorController)
    .environment(connectionManager)
    .environment(RouteManager())
    .environment(networkMonitor)
}
