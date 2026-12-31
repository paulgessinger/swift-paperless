//
//  DocumentDetailViewV4.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 21.02.26.
//

import AppShared
import AppViews
import Common
import DataModel
import Networking
import Persistence
import SwiftUI
import os

/// Per-field editors. On regular size class these render as popovers anchored
/// to the source aspect; on compact they adapt back to sheets. Splitting these
/// out from the auxiliary, always-sheet presentations lets each anchor
/// independently.
private enum FieldEdit: Identifiable, Hashable {
  case title
  case tags
  case asn
  case correspondent
  case documentType
  case date
  case storagePath
  case owner
  case customFields
  case customField(UInt)

  var id: Self { self }

  init?(field: Route.Action.EditTarget.Field) {
    switch field {
    case .title: self = .title
    case .tags: self = .tags
    case .asn: self = .asn
    case .correspondent: self = .correspondent
    case .documentType: self = .documentType
    case .date: self = .date
    case .storagePath: self = .storagePath
    case .owner: self = .owner
    case .customFields: self = .customFields
    case .notes: return nil
    }
  }

  var transitionID: TransitionID {
    switch self {
    case .title: .title
    case .tags: .tags
    case .asn: .asn
    case .correspondent: .correspondent
    case .documentType: .documentType
    case .date: .date
    case .storagePath: .storagePath
    case .owner: .owner
    case .customFields: .customFields
    case .customField(let id): .customField(id)
    }
  }

  /// `nil` for a field that isn't edited in the panel.
  init?(_ field: DetailField) {
    switch field {
    case .field(.asn): self = .asn
    case .field(.correspondent): self = .correspondent
    case .field(.documentType): self = .documentType
    case .field(.created): self = .date
    case .field(.storagePath): self = .storagePath
    case .field(.owner): self = .owner
    case .field(.tags): self = .tags
    case .field(.customField(let id)): self = .customField(id)
    case .customFieldsButton: self = .customFields
    case .field: return nil
    }
  }

  var detents: Set<PresentationDetent> {
    switch self {
    // The text field takes focus on appear, which forces the sheet to full height anyway.
    case .title: [.large]
    case .asn, .date: [.fraction(0.25), .medium]
    default: [.medium, .large]
    }
  }

  var popoverSize: CGSize {
    switch self {
    case .title: CGSize(width: 480, height: 240)
    case .asn: CGSize(width: 380, height: 240)
    case .date: CGSize(width: 380, height: 440)
    default: CGSize(width: 420, height: 520)
    }
  }
}

/// Large list and detail views that never show as popovers. Metadata, notes and
/// content cover the full screen on compact width; the rest are sheets.
private enum AuxiliarySheet: Identifiable, Hashable {
  case metadata
  case notes
  case content
  case duplicates
  case shareLink
  case detailFields

  var id: Self { self }
}

@MainActor
struct DocumentDetailViewV4: DocumentDetailViewProtocol {
  @State private var viewModel: DocumentDetailModel
  @Environment(DocumentStore.self) private var store
  @EnvironmentObject private var errorController: ErrorController
  @Environment(RouteManager.self) private var routeManager
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.openURL) private var openURL
  @Environment(\.isSplitViewDetail) private var isSplitViewDetail
  @Environment(\.isPushedWithoutPath) private var isPushedWithoutPath
  @Environment(\.dismiss) private var dismiss
  @Environment(\.onTint) private var onTint
  @Environment(ConnectionManager.self) private var connectionManager
  /// The session that collects edits where this view is shown, if there is one.
  @Environment(DocumentEditSession.self) private var sharedEditSession: DocumentEditSession?

  /// A document opened from this one where there is no navigation path.
  @State private var pushedDocument: Document?
  /// Fetches a document to open, so that a second tap doesn't open it twice.
  /// Cancelled when this view disappears, so it can't open over another screen.
  @State private var openingDocument: Task<Void, Never>?

  @State private var activeFieldEdit: FieldEdit? = nil
  @State private var activeSheet: AuxiliarySheet? = nil
  @State private var showPreview = false
  @State private var previewPage = 0
  @State private var pageZoomSource = PageZoomSource()
  // iPad-only: drives the .inspector-presented edit panel. Starts closed, so
  // the PDF isn't covered where the inspector can't sit beside it; the toolbar
  // button opens it. SceneStorage so the open/closed state persists across
  // app launches per scene.
  @SceneStorage("DocumentDetailEditInspectorVisible") private var showEditInspector = false
  @State private var isRefreshing = false
  @State private var showDeleteConfirmation = false
  @State private var deleted = false
  @State private var sharedFile: NamedShareItem?
  // Opened once the sheet is gone: a push during its dismissal leaves the new
  // screen without a navigation title.
  @State private var pendingDuplicate: UInt?

  private let appSettings = AppSettings.shared

  var navPath: Binding<[NavigationState]>? = nil

  @Namespace private var namespace

  init(
    store: DocumentStore,
    connection: Connection?,
    document: Document,
    navPath: Binding<[NavigationState]>?
  ) {
    _viewModel = State(
      initialValue: DocumentDetailModel(
        store: store,
        connection: connection,
        document: document
      )
    )
    self.navPath = navPath
  }

  /// PDF plus inspector, on iPad. An iPhone at regular width (iPhone Duo's
  /// inner display) shows the document beside the list, too narrow for the
  /// inspector to sit next to the PDF, so it keeps the iPhone layout.
  private var usesInspectorLayout: Bool {
    horizontalSizeClass == .regular && UIDevice.current.userInterfaceIdiom != .phone
  }

  private func handlePendingRoute() {
    guard let action = routeManager.pendingRoute?.action,
      case .document(let docId, let edit) = action,
      docId == viewModel.document.id
    else { return }
    routeManager.pendingRoute = nil
    switch edit {
    case .none:
      activeFieldEdit = nil
      if activeSheet == .notes {
        activeSheet = nil
      }
    case .field(let field):
      if let fieldEdit = FieldEdit(field: field) {
        // Edit popovers anchor to rows inside the inspector on iPad. Force
        // it open so the deep link doesn't silently no-op when the user
        // had previously collapsed the inspector.
        if usesInspectorLayout {
          showEditInspector = true
        }
        activeFieldEdit = fieldEdit
      } else if field == .notes {
        activeSheet = .notes
      }
    case .all:
      if usesInspectorLayout {
        showEditInspector = true
      }
    case .close:
      if usesInspectorLayout {
        showEditInspector = false
      }
      activeFieldEdit = nil
      if activeSheet == .notes {
        activeSheet = nil
      }
    }
  }

  private func deleteDocument() {
    let id = viewModel.document.id
    Task { @MainActor in
      do {
        try await store.deleteDocument(viewModel.savedDocument)
        sharedEditSession?.discard(id)
        deleted = true
        Haptics.shared.impact(style: .rigid)
        try await Task.sleep(for: .seconds(0.2))
        if let navPath {
          if let unsaved = sharedEditSession?.unsavedDocument {
            // A document opened before or after this one has edits, which can
            // only be saved while a document of the session is open.
            let remaining = navPath.wrappedValue.filter {
              if case .detail(let document) = $0 { document.id != id } else { true }
            }
            navPath.wrappedValue = remaining.isEmpty ? [.detail(document: unsaved)] : remaining
          } else {
            navPath.wrappedValue = []
          }
        } else if isPushedWithoutPath {
          dismiss()
        }
      } catch {
        errorController.push(mutationError: error)
      }
    }
  }

  /// In the split view's detail column, a document opens through its route,
  /// which selects it in the library in place of this one. Elsewhere it is
  /// pushed, keeping this document one step back: onto the given path, or onto
  /// the stack this view is in if it has none, like in the scanner.
  private func openDocument(id: UInt) {
    if isSplitViewDetail {
      routeManager.pendingRoute = Route(action: .document(id: id, edit: nil))
      return
    }
    guard openingDocument == nil else { return }
    openingDocument = Task {
      defer { if !Task.isCancelled { openingDocument = nil } }
      do {
        let document = try await store.document(id: id)
        guard !Task.isCancelled else { return }
        guard let document else {
          if let connectionID = connectionManager.activeConnectionId,
            let connection = connectionManager.connections[connectionID]
          {
            errorController.push(error: DocumentNotFoundError(id: id, connection: connection))
          }
          return
        }
        store.preloadThumbnail(for: document)
        if let navPath {
          navPath.wrappedValue.append(.detail(document: document))
        } else {
          pushedDocument = document
        }
      } catch {
        guard !Task.isCancelled else { return }
        Logger.shared.error("Unable to open document: \(error)")
        errorController.push(readError: error)
      }
    }
  }

  private func aspectLabel<T: Named>(id: UInt?, in collection: [UInt: T]) -> AspectLabel {
    guard let id else { return .notAssigned }
    guard let item = collection[id] else { return .private }
    return .text(item.name)
  }

  /// The editor for a field. Shown from the field's element in the panel, or from
  /// the panel itself for a field that is hidden.
  @ViewBuilder
  private func editor(for field: FieldEdit) -> some View {
    switch field {
    case .title: TitleEditSheet(viewModel: viewModel)
    case .tags: TagsEditSheet(viewModel: viewModel)
    case .asn: AsnEditSheet(viewModel: viewModel)
    case .correspondent: CorrespondentEditSheet(viewModel: viewModel)
    case .documentType: DocumentTypeEditSheet(viewModel: viewModel)
    case .date: DateEditSheet(viewModel: viewModel)
    case .storagePath: StoragePathEditSheet(viewModel: viewModel)
    case .owner: OwnerEditSheet(viewModel: viewModel)
    case .customFields: CustomFieldsEditSheet(viewModel: viewModel)
    case .customField(let id): CustomFieldsEditSheet(viewModel: viewModel, singleField: id)
    }
  }

  private var visibleFields: [DetailField] {
    DetailLayout.visible(
      selection: store.fieldSelection(for: .detail),
      customFields: store.customFields,
      canViewCustomFields: store.permissions.test(.view, for: .customField))
  }

  /// The active edit if its field has no element to anchor the editor to: a deep
  /// link can ask for a hidden field.
  private var unanchoredFieldEdit: Binding<FieldEdit?> {
    Binding(
      get: {
        guard let active = activeFieldEdit, active != .title,
          !visibleFields.contains(where: { FieldEdit($0) == active })
        else { return nil }
        return active
      },
      set: { activeFieldEdit = $0 })
  }

  private func aspect(
    _ field: DetailField, label: AspectLabel, showsName: Bool = true,
    accessory: EditableAspect.Accessory? = nil,
    openItems: [EditableAspect.OpenItem] = []
  ) -> some View {
    let edit = FieldEdit(field)
    return EditableAspect(
      title: showsName ? field.localizedName(customFields: store.customFields) : nil,
      label: label,
      systemImage: field.systemImage(customFields: store.customFields),
      action: { activeFieldEdit = edit },
      transitionID: edit?.transitionID,
      namespace: namespace,
      accessory: accessory ?? editAccessory,
      wide: DetailLayout.isWide(field, customFields: store.customFields),
      openItems: openItems
    )
  }

  private func openItems(url rawValue: CustomFieldRawValue?) -> [EditableAspect.OpenItem] {
    // A value like `nas.local:5000/x` parses with `nas.local` as its scheme, so
    // only URLs with a host, or schemes that need none, are offered.
    guard case .string(let string) = rawValue, let url = URL(string: string),
      let scheme = url.scheme?.lowercased(),
      url.host != nil || ["mailto", "tel", "sms"].contains(scheme)
    else { return [] }
    return [.init(id: string, title: string, open: { openURL(url) })]
  }

  private var editAccessory: EditableAspect.Accessory {
    store.userCanChange(document: viewModel.savedDocument) ? .edit : .locked
  }

  /// A field that has no editor in the panel.
  private func infoAspect(
    _ field: DetailField, label: AspectLabel, action: (() -> Void)? = nil,
    transitionID: TransitionID? = nil
  ) -> some View {
    EditableAspect(
      title: field.localizedName(customFields: store.customFields),
      label: label,
      systemImage: field.systemImage(customFields: store.customFields),
      action: action,
      transitionID: transitionID,
      namespace: transitionID.map { _ in namespace },
      accessory: action == nil ? .none : .disclosure)
  }

  @ViewBuilder
  private func customFieldAspect(_ id: UInt) -> some View {
    if let customField = store.customFields[id] {
      let field = DetailField.field(.customField(id))
      let rawValue = viewModel.document.customFields.first { $0.field == id }?.value
      switch CustomFieldFormatter.current.display(customField, rawValue) {
      case .unset:
        aspect(field, label: .notAssigned)
      case .text(let text), .longText(let text):
        aspect(field, label: .text(text))
      case .url(let text):
        aspect(field, label: .text(text), openItems: openItems(url: rawValue))
      case .boolean(let value):
        aspect(field, label: .text(String(localized: value ? .app(.yes) : .app(.no))))
      case .documentLinks(let ids):
        LinkedDocumentsAspect(
          title: customField.name,
          ids: ids,
          systemImage: field.systemImage(customFields: store.customFields),
          action: { activeFieldEdit = .customField(id) },
          transitionID: .customField(id),
          namespace: namespace,
          accessory: editAccessory,
          open: openDocument(id:))
      case .invalid:
        aspect(field, label: .invalid)
      }
    }
  }

  private var tagsSection: some View {
    DocumentTagsSection(
      tags: viewModel.document.tags.map { store.tags[$0] },
      action: {
        activeFieldEdit = .tags
      },
      transitionID: .tags,
      namespace: namespace,
      enabled: store.userCanChange(document: viewModel.savedDocument)
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text(.app(.tags)))
  }

  @ViewBuilder
  private func fieldElement(_ field: DetailField) -> some View {
    let document = viewModel.document
    switch field {
    case .field(.asn):
      aspect(
        field,
        label: document.asn.map { .text(String(localized: .app(.documentAsn($0)))) }
          ?? .notAssigned)
    case .field(.correspondent):
      aspect(field, label: aspectLabel(id: document.correspondent, in: store.correspondents))
    case .field(.documentType):
      aspect(field, label: aspectLabel(id: document.documentType, in: store.documentTypes))
    case .field(.created):
      aspect(
        field, label: .text(DocumentCell.dateFormatter.string(from: document.created)))
    case .field(.storagePath):
      aspect(field, label: aspectLabel(id: document.storagePath, in: store.storagePaths))
    case .field(.owner):
      aspect(
        field,
        label: aspectLabel(
          id: { if case .user(let id) = document.owner { return id } else { return nil } }(),
          in: store.users),
        accessory: store.userCanChangePermissions(document: viewModel.savedDocument)
          ? .edit : .locked)
    case .field(.added):
      infoAspect(
        field,
        label: document.added.map { .text(DocumentCell.dateFormatter.string(from: $0)) }
          ?? .notAssigned)
    case .field(.pageCount):
      infoAspect(
        field, label: document.pageCount.map { .text($0.formatted()) } ?? .notAssigned)
    case .field(.notes):
      infoAspect(
        field, label: .text(document.notes.count.formatted()),
        action: { activeSheet = .notes }, transitionID: .notes)
    case .field(.tags):
      tagsSection
    case .field(.customField(let id)):
      customFieldAspect(id)
    case .customFieldsButton:
      aspect(
        field, label: .text(field.localizedName(customFields: store.customFields)), showsName: false
      )
    case .field:
      EmptyView()
    }
  }

  private var fieldsHeader: some View {
    HStack {
      Text(.app(.documentDetailFieldsHeader))
        .font(.caption2)
        .fontWeight(.semibold)
        .textCase(.uppercase)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityAddTraits(.isHeader)

      Spacer()

      Button {
        activeSheet = .detailFields
      } label: {
        Image(systemName: "slider.horizontal.3")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .frame(width: 44, height: 44)
          .contentShape(.rect)
          .backport.matchedTransitionSource(id: TransitionID.detailFields, in: namespace)
      }
      .buttonStyle(.plain)
      // Keeps the full tap target without making the row as tall.
      .padding(.vertical, -10)
      .padding(.trailing, -8)
      .accessibilityLabel(Text(.app(.documentDetailCustomizeFields)))
    }
  }

  private var detailFields: some View {
    // Inspector lays out one column so each aspect spans full width;
    // iPhone keeps the two-column pill layout.
    let columns = usesInspectorLayout ? 1 : 2
    let customFields = store.customFields
    let fields = visibleFields
    let rows = DetailLayout.rows(
      fields, columns: columns,
      isWide: { DetailLayout.isWide($0, customFields: customFields) })

    return VStack(alignment: .leading, spacing: 12) {
      ForEach(rows, id: \.self) { row in
        HStack(alignment: .top, spacing: 12) {
          ForEach(row, id: \.self) { field in
            fieldElement(field)
              // Without a minimum a long label would claim more than its half.
              .frame(minWidth: 0, maxWidth: .infinity)
              .apply {
                if let edit = FieldEdit(field) {
                  $0.editPopover(
                    forFieldEdit: edit, active: $activeFieldEdit,
                    transitionNamespace: namespace
                  ) {
                    editor(for: edit)
                  }
                } else {
                  $0
                }
              }
          }
          if row.count < columns,
            !row.contains(where: { DetailLayout.isWide($0, customFields: customFields) })
          {
            Color.clear.frame(minWidth: 0, maxWidth: .infinity, maxHeight: 0)
          }
        }
      }
    }
    .animation(.spring(duration: 0.25), value: fields)
  }

  @ViewBuilder
  private var readOnlyExplanation: some View {
    let document = viewModel.savedDocument
    if !store.userCanChange(document: document) {
      let reason: LocalizedStringResource =
        if !store.permissions.test(.change, for: .document) {
          .app(.documentReadOnlyNoGlobalPermission)
        } else if case .user(let ownerId) = document.owner, let owner = store.users[ownerId] {
          .app(.documentReadOnlyOwnedBy(owner.username))
        } else {
          .app(.documentReadOnlyNotOwner)
        }

      notice(reason, systemImage: "lock.fill", style: .secondary)
    }
  }

  /// Unsaved edits after which the user can't view or change the document. The
  /// permissions editor warns as well, but it closes long before the save.
  private var accessLossWarning: LocalizedStringResource? {
    store.currentUser?.accessLossWarning(
      from: viewModel.savedDocument, to: viewModel.document)
  }

  private func notice(
    _ text: LocalizedStringResource, systemImage: String, style: some ShapeStyle
  ) -> some View {
    Label(localized: text, systemImage: systemImage)
      .font(.footnote)
      .foregroundStyle(style)
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
  }

  @ViewBuilder
  private var duplicatesNotice: some View {
    if !viewModel.duplicates.isEmpty {
      Button {
        activeSheet = .duplicates
      } label: {
        HStack {
          Label {
            Text(.documentMetadata(.duplicates))
          } icon: {
            Image(systemName: "doc.on.doc.fill")
              .foregroundStyle(.orange)
          }
          Spacer()
          Text(viewModel.duplicates.count, format: .number)
            .foregroundStyle(.secondary)
          Image(systemName: "chevron.right")
            .fontWeight(.semibold)
            .foregroundStyle(.tertiary)
        }
        .font(.footnote)
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(.rect(cornerRadius: 12))
        .backport.matchedTransitionSource(id: TransitionID.duplicates, in: namespace)
      }
      .buttonStyle(.plain)
      .transition(.opacity.combined(with: .move(edge: .top)))
    }
  }

  private struct BottomBarButton<S: ShapeStyle>: View {
    let label: LocalizedStringResource
    let image: String
    let action: () -> Void
    let transitionID: TransitionID?
    let namespace: Namespace.ID?
    let badge: String?
    let style: S

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ScaledMetric(relativeTo: .title2) private var iconSize = 24

    init(
      label: LocalizedStringResource,
      image: String,
      action: @escaping () -> Void,
      transitionID: TransitionID? = nil,
      namespace: Namespace.ID? = nil,
      badge: String? = nil,
      style: S = .primary
    ) {
      self.label = label
      self.image = image
      self.action = action
      self.transitionID = transitionID
      self.namespace = namespace
      self.badge = badge
      self.style = style
    }

    private var isRegular: Bool { horizontalSizeClass == .regular }

    var body: some View {
      // Regular width: match the SearchablePDFPreview search button — 13pt
      // padding, semibold .title2 icon, circular glass. No badge, so the circle
      // isn't stretched.
      Button(action: action) {
        HStack {
          Label(localized: label, systemImage: image)
            .font(.title2)
            .fontWeight(isRegular ? .semibold : .regular)
            .labelStyle(.iconOnly)
            .frame(width: iconSize, height: iconSize)

          if !isRegular, let badge {
            Text(badge)
          }
        }
        .padding(isRegular ? 13 : 10)
        .apply {
          if let transitionID, let namespace {
            $0.backport.matchedTransitionSource(id: transitionID, in: namespace)
          } else {
            $0
          }
        }
        .apply {
          if isRegular {
            $0.backport.glassEffect(.regular.interactive(), in: Circle())
          } else {
            $0.backport.glassEffect(.regular.interactive())
          }
        }
      }
      .foregroundStyle(style)
    }
  }

  // The bare metadata/notes/delete buttons. Used inline on iPhone (inside
  // the `metadataBar` glass capsule) and on iPad as the trailing slot of
  // SearchablePDFPreview's bottom bar.
  @ViewBuilder
  private var metadataActionButtons: some View {
    BottomBarButton(
      label: .documentMetadata(.metadata), image: "info.circle",
      action: {
        activeSheet = .metadata
      },
      transitionID: .metadata,
      namespace: namespace,
      badge: nil
    )

    // The notes field opens them instead, and is the source of their transition.
    if !visibleFields.contains(.field(.notes)) {
      BottomBarButton(
        label: .documentMetadata(.notes), image: "note.text",
        action: {
          activeSheet = .notes
        },
        transitionID: .notes,
        namespace: namespace,
        badge: viewModel.document.notes.count > 0 ? "\(viewModel.document.notes.count)" : nil
      )
    }

    BottomBarButton(
      label: .documentMetadata(.content), image: "doc.plaintext",
      action: {
        activeSheet = .content
      },
      transitionID: .content,
      namespace: namespace
    )

    let canDelete = store.userCanDelete(document: viewModel.savedDocument)

    BottomBarButton(
      label: deleted ? .app(.documentDeleted) : .app(.delete),
      image: deleted ? "checkmark.circle.fill" : canDelete ? "trash" : "trash.slash",
      action: {
        if appSettings.documentDeleteConfirmation {
          showDeleteConfirmation = true
        } else {
          deleteDocument()
        }
      },
      style: canDelete ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)
    )
    .contentTransition(.symbolEffect)
    .disabled(!canDelete)
    .opacity(1)
    .confirmationDialog(
      String(localized: .app(.confirmationPromptTitle)),
      isPresented: $showDeleteConfirmation,
      titleVisibility: .visible
    ) {
      Button(String(localized: .app(.delete)), role: .destructive) {
        deleteDocument()
      }
      Button(String(localized: .app(.cancel)), role: .cancel) {}
    }
  }

  /// Whether the button to save the collected edits is offered.
  private var showsSave: Bool {
    sharedEditSession.map { $0.hasUnsavedChanges || $0.isSaving } ?? false
  }

  /// Runs an action that animates the save button once the menu has about folded
  /// back into it. SwiftUI doesn't report when a menu is gone.
  private func afterMenuDismissal(_ action: @escaping @MainActor () async -> Void) {
    Task {
      try? await Task.sleep(for: .seconds(0.3))
      await action()
    }
  }

  /// The alternatives to saving and staying.
  @ViewBuilder
  private func saveMenu(_ session: DocumentEditSession) -> some View {
    // The split view's detail column has nothing to close.
    if !isSplitViewDetail {
      Button {
        afterMenuDismissal {
          if await session.save(in: store, reportingTo: errorController) {
            navPath?.wrappedValue = []
          }
        }
      } label: {
        Label(localized: .app(.documentEditsSaveAndClose), systemImage: "checkmark")
      }
      .tint(.primary)
    }
    Button(role: .destructive) {
      afterMenuDismissal { session.discard() }
    } label: {
      Label(localized: .app(.discardChanges), systemImage: "arrow.uturn.backward")
    }
    .tint(.red)
  }

  /// Fills the space it is offered, with a chevron that opens ``saveMenu(_:)``,
  /// or is a circle like the regular-width bar buttons if `iconOnly`, where only
  /// a long press opens it. Shows a spinner in place of its content while saving.
  private func saveButton(_ session: DocumentEditSession, iconOnly: Bool = false) -> some View {
    HStack(spacing: 0) {
      Menu {
        saveMenu(session)
      } label: {
        Label(localized: .app(.save), systemImage: "checkmark")
          .apply {
            if iconOnly {
              $0.labelStyle(.iconOnly).font(.title2.weight(.semibold))
            } else {
              $0.font(.headline)
            }
          }
          .lineLimit(1)
          .minimumScaleFactor(0.7)
          .padding(.horizontal, iconOnly ? 13 : 10)
          .frame(maxWidth: iconOnly ? nil : .infinity, maxHeight: .infinity)
          .contentShape(.rect)
      } primaryAction: {
        Task { await session.save(in: store, reportingTo: errorController) }
      }

      if !iconOnly {
        Capsule()
          .fill(onTint.opacity(0.4))
          .frame(width: 1)
          .padding(.vertical, 12)

        Menu {
          saveMenu(session)
        } label: {
          Label(localized: .app(.more), systemImage: "chevron.up")
            .labelStyle(.iconOnly)
            .font(.footnote.weight(.bold))
            .padding(.leading, 11)
            .padding(.trailing, 15)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
        }
      }
    }
    .foregroundStyle(onTint)
    .opacity(session.isSaving ? 0 : 1)
    .overlay {
      if session.isSaving {
        ProgressView()
          .tint(onTint)
          .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.15), value: session.isSaving)
    .contentShape(.capsule)
    // Behind the menus rather than around them: a menu morphs out of the glass
    // that contains it, and after that the button no longer fades out.
    .background {
      Color.clear.backport.glassEffect(
        .regular.tint(.accentColor).interactive(), in: Capsule(), orFill: Color.accentColor)
    }
    .buttonStyle(.plain)
    .allowsHitTesting(!session.isSaving)
  }

  /// Shoots up with a slight overshoot, and drops away without one.
  private var saveButtonAnimation: Animation {
    showsSave ? .spring(duration: 0.25, bounce: 0.2) : .spring(duration: 0.16, bounce: 0)
  }

  /// The inspector has the save button while it is open.
  private var showsSaveInBar: Bool {
    showsSave && !(usesInspectorLayout && showEditInspector)
  }

  @ViewBuilder
  private var metadataBar: some View {
    HStack {
      if let sharedEditSession, showsSaveInBar {
        saveButton(sharedEditSession)
          .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      GlassEffectContainerCompat {
        HStack {
          metadataActionButtons
        }
        .apply {
          if #unavailable(iOS 26.0) {
            $0.background {
              RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.thinMaterial)
            }
          } else {
            $0
          }
        }
      }
      .fixedSize(horizontal: true, vertical: false)
    }
    // The save button takes the height of the buttons beside it.
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .trailing)
    .padding()
    .animation(saveButtonAnimation, value: showsSaveInBar)
  }

  @ViewBuilder
  private var shareMenuContent: some View {
    Button {
      activeSheet = .shareLink
    } label: {
      Label(localized: .app(.shareLink), systemImage: "link")
    }

    if let url = viewModel.documentUrl {
      ShareLink(item: url) {
        Label(localized: .app(.documentLink), systemImage: "safari")
      }
    }

    Menu {
      let deepLinks = viewModel.deepLinks

      if let url = deepLinks.withoutServer?.url {
        ShareLink(item: url) {
          Text(.app(.documentDeepLinkWithoutBackend))
        }
      }

      if let url = deepLinks.withServer?.url {
        ShareLink(item: url) {
          Text(.app(.documentDeepLinkWithBackend))
        }
      }
    } label: {
      Label(localized: .app(.documentDeepLink), systemImage: "app")
    }

    Divider()

    let archiveURL: URL? =
      if case .loaded(url: let url, content: _) = viewModel.download { url } else { nil }
    let originalURL: URL? =
      if case .loaded(url: let url) = viewModel.originalDownload { url } else { nil }

    Menu {
      Button {
        share(original: false)
      } label: {
        Label(localized: .app(.shareArchive), systemImage: "doc.zipper")
      }
      .disabled(archiveURL == nil)

      Button {
        share(original: true)
      } label: {
        Label(localized: .app(.shareOriginal), systemImage: "doc")
      }
      .disabled(originalURL == nil)
    } label: {
      Label(localized: .app(.shareDocument), systemImage: "square.and.arrow.up")
    }
  }

  private var previewEnabled: Bool {
    switch viewModel.download {
    case .loaded:
      return true
    default:
      return false
    }
  }

  @ViewBuilder
  private var previewContent: some View {
    if case .loaded(url: _, content: let content) = viewModel.download {
      NavigationStack {
        switch content {
        case .pdf(let document):
          SearchablePDFPreview(
            document: document,
            currentPage: $previewPage
          )
          .ignoresSafeArea(.container)
          .navigationBarTitleDisplayMode(.inline)
          .navigationTitle(viewModel.document.title)
          .background {
            if #available(iOS 18.0, *) {
              PageZoomTransition(source: pageZoomSource, page: previewPage)
            }
          }
        case .file(let url):
          QuickLookView(url: url)
            .ignoresSafeArea(.container, edges: .bottom)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(viewModel.document.title)
            .toolbar {
              ToolbarItem(placement: .topBarLeading) {
                CancelIconButton {
                  showPreview = false
                }
              }
            }
        }
      }
      // Preview is full-screen; other sheets keep `sheetZoomTransition` (iOS 26+) for detents.
      .backport.navigationTransitionZoom(sourceID: TransitionID.doc, in: namespace)
    }
  }

  // The aspects/tags/title block. Used inline in the iPhone layout and
  // inside the iPad inspector. Popovers attach to their source views, so the
  // anchoring is the same whichever container hosts the panel.
  @ViewBuilder
  private var editPanel: some View {
    @Bindable var viewModel = viewModel
    VStack(alignment: .leading, spacing: 16) {
      DocumentTitleView(
        title: viewModel.document.title,
        transitionID: .title,
        namespace: namespace,
        action: { activeFieldEdit = .title },
        enabled: store.userCanChange(document: viewModel.savedDocument)
      )
      .editPopover(
        forFieldEdit: .title,
        active: $activeFieldEdit,
        transitionNamespace: namespace
      ) {
        editor(for: .title)
      }

      readOnlyExplanation

      if let accessLossWarning {
        notice(accessLossWarning, systemImage: "exclamationmark.triangle.fill", style: .red)
          .transition(.opacity.combined(with: .move(edge: .top)))
      }

      duplicatesNotice

      VStack(alignment: .leading, spacing: 8) {
        fieldsHeader

        detailFields
          .animation(.spring(duration: 0.25), value: viewModel.document)
      }
    }
    .background(alignment: .top) {
      Color.clear
        .frame(height: 1)
        .popover(item: unanchoredFieldEdit) { field in
          DeferredPopoverContent(size: field.popoverSize) { editor(for: field) }
            #if !targetEnvironment(macCatalyst)
              .presentationDetents(field.detents)
              .presentationCompactAdaptation(.sheet)
            #endif
        }
    }
    .animation(.spring(duration: 0.25), value: viewModel.duplicates)
    .animation(.spring(duration: 0.25), value: accessLossWarning)
  }

  // iPhone layout: horizontal page preview + edit panel stacked in a scroll
  // view, metadata bar pinned to the bottom.
  @ViewBuilder
  private var compactBody: some View {
    ScrollView(.vertical) {
      VStack(alignment: .leading, spacing: 16) {
        DocumentPreview(
          document: viewModel.document,
          downloadState: viewModel.download,
          isRefreshing: viewModel.isValidatingPreview,
          currentPage: $previewPage,
          transitionID: TransitionID.doc,
          transitionNamespace: namespace,
          zoomSource: pageZoomSource,
          onTap: previewEnabled ? { showPreview = true } : nil
        )
        .frame(maxWidth: .infinity)
        .accessibilityLabel(.app(.documentOpen))

        editPanel
          .padding(.horizontal)
      }
      .padding(.bottom)
    }
    .refreshable {
      let model = viewModel
      // The detail load falls back to the cache while offline instead of
      // throwing, so the notice comes from the network state, not an error.
      // Remembered, so a load that does throw doesn't say it a second time.
      let announcedOffline = errorController.noteOfflineIfNeeded()
      async let load: () = model.startLoad(onError: {
        guard !announcedOffline else { return }
        errorController.push(readError: $0)
      })
      // Only on pull-to-refresh, not inside `load()`: refreshing permissions
      // means a full element sync, which is not what opening a document should
      // cost.
      async let permissions: () = model.refreshPermissions()
      _ = await (load, permissions)
    }
    .safeAreaInset(edge: .bottom) {
      metadataBar
    }
  }

  // iPad layout: full SearchablePDFPreview as the primary surface; the
  // metadata buttons are merged into the same bottom bar as the search
  // button. Edit panel goes into a resizable, togglable inspector.
  @ViewBuilder
  private var regularBody: some View {
    let contentReady: Bool = {
      if case .loaded = viewModel.download { return true }
      return false
    }()

    // PDF mounts as soon as the document is loaded, with a scrim layered on
    // top until then. Animating the scrim's opacity is more reliable than
    // animating PDFKit's insertion — PDFView's own layout phase otherwise
    // races the SwiftUI fade and you end up seeing nothing.
    ZStack {
      if case .loaded(url: _, content: .pdf(let pdfDocument)) = viewModel.download {
        SearchablePDFPreview(
          document: pdfDocument,
          currentPage: $previewPage,
          showsDismissButton: false,
          extendsBehindTopBar: true
        ) {
          // Inject the metadata/notes/delete trio into the same row as the
          // search button so they share the bar's vertical position.
          HStack {
            if let sharedEditSession, showsSaveInBar {
              saveButton(sharedEditSession, iconOnly: true)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            metadataActionButtons
          }
          .fixedSize()
          .animation(saveButtonAnimation, value: showsSaveInBar)
        }
      } else if case .loaded(url: _, content: .file(let url)) = viewModel.download {
        QuickLookView(url: url)
          .safeAreaInset(edge: .bottom) {
            metadataBar
          }
      }

      Color(.secondarySystemBackground)
        .ignoresSafeArea()
        .overlay {
          ProgressView()
            .controlSize(.large)
            .scaleEffect(1.0)
        }
        .opacity(contentReady ? 0 : 1)
        .animation(.easeOut(duration: 0.35), value: contentReady)
        .allowsHitTesting(!contentReady)
    }
    .inspector(isPresented: $showEditInspector) {
      ScrollView {
        editPanel
          .padding()
      }
      .scrollBounceBehavior(.basedOnSize)
      .safeAreaInset(edge: .bottom) {
        VStack {
          if let sharedEditSession, showsSave {
            saveButton(sharedEditSession)
              .frame(height: 50)
              .padding()
              .transition(.move(edge: .bottom).combined(with: .opacity))
          }
        }
        .frame(maxWidth: .infinity)
        .animation(saveButtonAnimation, value: showsSave)
      }
      // Resizable inspector. SwiftUI doesn't expose the user-set width as a
      // binding, so persisting the resize across launches isn't directly
      // possible — exposing min/ideal/max at least lets the user drag.
      .inspectorColumnWidth(min: 280, ideal: 360, max: 560)
    }
  }

  private func share(original: Bool) {
    Task {
      do {
        guard let url = try await viewModel.fileForSharing(original: original) else { return }
        TelemetryService.record(.documentShare)
        sharedFile = NamedShareItem(
          url: url, name: store.shareFilename(for: viewModel.document, original: original))
      } catch {
        Logger.shared.error("Getting the file to share failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  private func toggleKeptOffline() {
    let documentID = viewModel.document.id
    let kept = store.isKeptOffline(documentID)
    Task {
      do {
        try await store.setKeptOffline(documentID, !kept)
      } catch {
        Logger.shared.error("Keeping a document offline failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  /// Whether `sheet` covers the whole screen. A sheet at full height pushes back
  /// the one this view is in, and one that zooms out of the bottom bar leaves
  /// the gap below it in sight.
  private func isFullScreen(_ sheet: AuxiliarySheet) -> Bool {
    guard !usesInspectorLayout, !isSplitViewDetail else { return false }
    switch sheet {
    case .metadata, .notes, .content: return true
    case .duplicates, .shareLink, .detailFields: return false
    }
  }

  /// `activeSheet` if it is presented in the given style. Only the presentation
  /// that shows it can clear it.
  private func activeSheet(fullScreen: Bool) -> Binding<AuxiliarySheet?> {
    Binding(
      get: { activeSheet.flatMap { isFullScreen($0) == fullScreen ? $0 : nil } },
      set: { new in
        if let activeSheet, isFullScreen(activeSheet) != fullScreen { return }
        activeSheet = new
      })
  }

  @ViewBuilder
  private func auxiliaryContent(_ sheet: AuxiliarySheet) -> some View {
    switch sheet {
    case .metadata:
      DocumentMetadataView(document: $viewModel.savedDocument, metadata: $viewModel.metadata)
        .environment(store)
        .environmentObject(errorController)
        .sheetZoomTransition(sourceID: TransitionID.metadata, in: namespace)

    case .notes:
      DocumentNoteView(document: $viewModel.savedDocument)
        .environment(store)
        .environmentObject(errorController)
        .sheetZoomTransition(sourceID: TransitionID.notes, in: namespace)

    case .content:
      DocumentContentView(
        document: $viewModel.savedDocument, isDocumentLoaded: viewModel.isDocumentLoaded
      )
      .environment(store)
      .sheetZoomTransition(sourceID: TransitionID.content, in: namespace)

    case .duplicates:
      DocumentDuplicatesView(duplicates: viewModel.duplicates) { id in
        pendingDuplicate = id
        activeSheet = nil
      }
      .sheetZoomTransition(sourceID: TransitionID.duplicates, in: namespace)

    case .shareLink:
      ShareLinkView(document: viewModel.document)

    case .detailFields:
      NavigationStack {
        DetailFieldsView()
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              CancelIconButton()
            }
          }
      }
      .sheetZoomTransition(sourceID: TransitionID.detailFields, in: namespace)
    }
  }

  var body: some View {
    Group {
      if usesInspectorLayout {
        regularBody
      } else {
        compactBody
          // Edit popovers and the bottom bar follow the iPhone layout too.
          .environment(\.horizontalSizeClass, .compact)
      }
    }
    .navigationTitle(String(localized: .app(.details)))
    .navigationBarTitleDisplayMode(.inline)

    .toolbar {
      if store.canKeepOffline {
        ToolbarItem(placement: .topBarTrailing) {
          let kept = store.isKeptOffline(viewModel.document.id)
          let keptByView = store.keptOfflineBySavedViewsDescription(for: viewModel.document.id)
          if let keptByView {
            Menu {
              Text(keptByView)
              Button(action: toggleKeptOffline) {
                Label(
                  localized: kept ? .app(.stopKeepingOffline) : .app(.keepOffline),
                  systemImage: kept ? "arrow.down.circle.fill" : "arrow.down.circle"
                )
              }
            } label: {
              Label(keptByView, systemImage: "arrow.down.circle.fill")
                .labelStyle(.iconOnly)
            }
          } else {
            Button(action: toggleKeptOffline) {
              Label(
                localized: kept ? .app(.stopKeepingOffline) : .app(.keepOffline),
                systemImage: kept ? "arrow.down.circle.fill" : "arrow.down.circle"
              )
              .labelStyle(.iconOnly)
            }
          }
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          shareMenuContent
        } label: {
          Label(localized: .app(.share), systemImage: "square.and.arrow.up")
            .labelStyle(.iconOnly)
        }
      }
      if usesInspectorLayout {
        // The regular layout's primary surface is a PDFKit view, not a scroll
        // view, so `.refreshable` has nothing to bind to and would be a silent
        // no-op — this button is the iPad's only way to reach the refresh path
        // (picking up a new server-side version, notes and metadata).
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            Task {
              isRefreshing = true
              let announcedOffline = errorController.noteOfflineIfNeeded()
              await viewModel.startLoad(onError: {
                guard !announcedOffline else { return }
                errorController.push(readError: $0)
              })
              isRefreshing = false
            }
          } label: {
            // Spin the icon rather than swapping in a ProgressView: a vertical
            // toolbar sizes a bare ProgressView to the whole bar for a few frames.
            if #available(iOS 18.0, *) {
              Label(localized: .app(.documentDetailRefresh), systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
                .symbolEffect(.rotate, isActive: isRefreshing)
            } else if isRefreshing {
              ProgressView()
                .accessibilityLabel(Text(.app(.documentDetailRefresh)))
            } else {
              Label(localized: .app(.documentDetailRefresh), systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
            }
          }
          .disabled(isRefreshing)
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            showEditInspector.toggle()
          } label: {
            // An image, not a `Label`: the toolbar drops overlays on a `Label`.
            Image(systemName: "sidebar.right")
              .accessibilityLabel(Text(.app(.edit)))
              // The duplicates notice lives in the inspector, out of sight here.
              .overlay(alignment: .topTrailing) {
                if !showEditInspector, !viewModel.duplicates.isEmpty {
                  Circle()
                    .fill(.orange)
                    .frame(width: 8, height: 8)
                    .offset(x: 3, y: -3)
                }
              }
          }
        }
      }
    }

    .sheet(item: activeSheet(fullScreen: false)) {
      if let pendingDuplicate {
        self.pendingDuplicate = nil
        openDocument(id: pendingDuplicate)
      }
    } content: {
      auxiliaryContent($0)
    }
    .fullScreenCover(item: activeSheet(fullScreen: true)) {
      auxiliaryContent($0)
    }
    .namedShareSheet(item: $sharedFile)
    .navigationDestination(item: $pushedDocument) { document in
      DocumentDetailView(store: store, document: document)
        .environment(\.isPushedWithoutPath, true)
    }

    .fullScreenCover(isPresented: $showPreview) {
      previewContent
    }

    .onAppear {
      if let sharedEditSession { viewModel.join(sharedEditSession) }
    }

    .task {
      await viewModel.startLoad()
    }

    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
    ) { _ in
      Task { await viewModel.restoreAfterBackground() }
    }

    // The load outlives the task that starts it (see `startLoad`), so dismissal
    // has to end it explicitly — otherwise it keeps running for a view nobody
    // is looking at, and can toast over the screen that replaced it.
    .onDisappear {
      viewModel.cancelLoad()
      openingDocument?.cancel()
      openingDocument = nil
    }

    .onChange(of: routeManager.pendingRoute, initial: true, handlePendingRoute)

    // External mutations (e.g. the document-list swipe action that strips
    // inbox tags) update the store but don't reach our local copy. Sync from
    // the server-confirmed event so the edit panel stays in lock-step.
    .onEvent(from: store.events) { event in
      guard case .changeReceived(let updated) = event,
        updated.id == viewModel.document.id
      else { return }
      viewModel.savedDocument = updated
    }
  }
}

// MARK: - Helpers

/// One-frame-deferred wrapper that holds an empty placeholder of the
/// popover's ideal size during the very first render pass, then mounts the
/// real content on the next runloop tick. This prevents toolbar items and
/// `.searchable` from registering against the source view's parent
/// NavigationStack while the popover host is still being set up.
private struct DeferredPopoverContent<Content: View>: View {
  let size: CGSize
  @ViewBuilder let content: () -> Content
  @State private var ready = false

  var body: some View {
    Group {
      if ready {
        content()
      } else {
        Color.clear
      }
    }
    .frame(idealWidth: size.width, idealHeight: size.height)
    .task { ready = true }
  }
}

extension View {
  /// Applies `.zoom` navigation transition only on iOS 26+.
  /// On iOS 18, the zoom transition forces full-screen presentation which breaks sheet detent interaction.
  fileprivate func sheetZoomTransition(sourceID: some Hashable, in namespace: Namespace.ID)
    -> some View
  {
    apply {
      #if targetEnvironment(macCatalyst)
        $0
      #else
        if #available(iOS 26.0, *) {
          $0.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
          $0
        }
      #endif
    }
  }

  /// Presents the per-field editor anchored to the source view. Renders as a
  /// popover on regular size class and as a sheet (with the field's detents)
  /// on compact via `presentationCompactAdaptation(.sheet)`. The shared
  /// `active` enum drives a derived isPresented binding so deep-link routing
  /// and aspect taps both flow through one piece of state.
  ///
  /// The field's `popoverSize` only affects the popover layer — sheets ignore it and
  /// honour its detents instead.
  ///
  /// The zoom transition matching the field's pill is applied here, on the
  /// presented root, rather than inside `content()`: the deferred content is
  /// not mounted during the first frame, and both iOS 26 and iOS 27 resolve
  /// the presentation transition at presentation time — a transition
  /// modifier that only appears after the deferral tick is ignored.
  fileprivate func editPopover<Content: View>(
    forFieldEdit field: FieldEdit,
    active: Binding<FieldEdit?>,
    transitionNamespace: Namespace.ID,
    @ViewBuilder content: @escaping () -> Content
  ) -> some View {
    let isPresented = Binding(
      get: { active.wrappedValue == field },
      set: { newValue in
        if !newValue, active.wrappedValue == field {
          active.wrappedValue = nil
        }
      }
    )
    return popover(isPresented: isPresented) {
      // SwiftUI evaluates the popover content closure once in the source's
      // environment before the popover host installs its own scope; during
      // that frame, the picker sheet's `.searchable` and `.toolbar` items
      // register preferences against the *parent column's* nav bar and
      // visibly merge with the share/inspector buttons until the popover
      // host takes over. Deferring the first render of `content()` past
      // that frame keeps those modifiers from running in the wrong scope.
      DeferredPopoverContent(size: field.popoverSize, content: content)
        .sheetZoomTransition(sourceID: field.transitionID, in: transitionNamespace)
        #if !targetEnvironment(macCatalyst)
          .presentationDetents(field.detents)
          .presentationCompactAdaptation(.sheet)
        #endif
    }
  }
}

// MARK: - Previews

extension Tag {
  fileprivate init(name: String, color: Color) {
    self.init(
      id: 0, isInboxTag: false, name: name, slug: "", color: color.hex, match: "",
      matchingAlgorithm: .auto, isInsensitive: true)
  }
}

#Preview("EditableAspect", traits: .sizeThatFitsLayout) {
  VStack(alignment: .leading, spacing: 12) {
    EditableAspect(
      title: String(localized: .app(.asn)),
      label: .text(String(localized: .app(.documentAsn(42)))), systemImage: "qrcode")
    EditableAspect(
      title: String(localized: .app(.correspondent)),
      label: .text("Preview Correspondent"), systemImage: "person.fill")
    EditableAspect(
      title: String(localized: .app(.documentType)),
      label: .text("Preview Type"), systemImage: "doc.fill")
    EditableAspect(
      title: String(localized: .app(.sortOrderOwner)),
      label: .notAssigned, systemImage: "person.badge.key.fill")
    EditableAspect(
      title: String(localized: .app(.sortOrderOwner)),
      label: .private, systemImage: "person.badge.key.fill")

    DocumentTagsSection(
      tags: [
        Tag(name: "Inbox", color: Color.purple),
        Tag(name: "Bank", color: Color.blue),
        Tag(name: "Travel Document", color: Color.green),
        Tag(name: "Short", color: Color.green),
        Tag(name: "Important", color: Color.red),
        Tag(name: "Book", color: Color.yellow),
        Tag(
          name: "I am a very long tag name that will not fit in most places in the UI",
          color: Color.red),
        nil,
      ],
      action: nil,
      transitionID: nil,
      namespace: nil
    )
  }
  .padding()
}

private struct DocumentDetailViewV4PreviewHelper: View {
  @State private var store = DocumentStore.preview(TransientRepository())
  @StateObject private var errorController = ErrorController()
  @State private var connectionManager = ConnectionManager(
    database: try! Database.inMemory(), previewMode: true)

  @State private var document: Document?
  @State private var navPath = [NavigationState]()

  let documentId: UInt

  init(id documentId: UInt) {
    self.documentId = documentId
  }

  var body: some View {
    NavigationStack {
      if let document {
        DocumentDetailViewV4(
          store: store,
          connection: connectionManager.connection,
          document: document,
          navPath: $navPath
        )
      } else {
        Text("No document")
      }
    }
    .environment(store)
    .environmentObject(errorController)
    .environment(RouteManager())
    .task {
      do {
        let repository = store.previewRepository(as: TransientRepository.self)
        repository.addUser(User(id: 1, isSuperUser: true, username: "preview", groups: []))
        try repository.login(userId: 1)

        let correspondent = try await repository.create(
          correspondent: ProtoCorrespondent(name: "Some bank")
        )
        let healthInsurance = try await repository.create(
          correspondent: ProtoCorrespondent(name: "Health Insurance Co.")
        )
        let documentType = try await repository.create(
          documentType: ProtoDocumentType(name: "Preview Type")
        )
        let invoiceType = try await repository.create(
          documentType: ProtoDocumentType(name: "Invoice")
        )
        let storagePath = try await repository.create(
          storagePath: ProtoStoragePath(name: "Preview Storage")
        )
        let archivePath = try await repository.create(
          storagePath: ProtoStoragePath(name: "Archive/2026")
        )
        let inboxTag = try await repository.create(
          tag: ProtoTag(name: "Inbox", color: Color.blue.hex))
        let financeTag = try await repository.create(
          tag: ProtoTag(name: "Finance", color: Color.green.hex)
        )
        let urgentTag = try await repository.create(
          tag: ProtoTag(name: "Urgent", color: Color.red.hex))
        let taxesTag = try await repository.create(
          tag: ProtoTag(name: "Taxes", color: Color.orange.hex))
        let personalTag = try await repository.create(
          tag: ProtoTag(name: "Personal", color: Color.purple.hex)
        )
        let archiveTag = try await repository.create(
          tag: ProtoTag(name: "Archive", color: Color.gray.hex))

        try await repository.create(
          document: ProtoDocument(
            title: "Preview document",
            // title:
            //   "Preview document which has a title that is very long and also needs to be handled without completely breaking the layout",
            asn: 42,
            documentType: documentType.id,
            correspondent: correspondent.id,
            tags: [
              inboxTag.id, financeTag.id, urgentTag.id, taxesTag.id, personalTag.id, archiveTag.id,
            ],
            created: Calendar.current.date(byAdding: .day, value: -10, to: .now) ?? .now,
            storagePath: storagePath.id
          ),
          url: #URL(
            "https://github.com/paulgessinger/swift-paperless/raw/refs/heads/main/Preview%20PDFs/street.pdf"
          )
        )

        try await store.sync()
        let documents = try await store.repository.documents(filter: .default).fetch(limit: 100_000)
        let firstDocument = documents.first
        if var firstDocument {
          firstDocument.owner = .user(1)
          firstDocument.pageCount = 12
          firstDocument.tags.append(666)
          document = try await repository.update(document: firstDocument)

          repository.setSuggestions(
            Suggestions(
              correspondents: [healthInsurance.id],
              tags: [financeTag.id, archiveTag.id],
              documentTypes: [invoiceType.id],
              storagePaths: [archivePath.id],
              dates: [
                Calendar.current.date(byAdding: .day, value: -3, to: .now) ?? .now,
                Calendar.current.date(byAdding: .day, value: -7, to: .now) ?? .now,
              ]
            ),
            for: firstDocument.id
          )
        }
      } catch {
        print(error)
      }
    }
  }
}

#Preview("DocumentDetailViewV4") {
  DocumentDetailViewV4PreviewHelper(id: 2)
}
