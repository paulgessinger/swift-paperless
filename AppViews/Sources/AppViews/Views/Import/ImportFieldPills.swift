//
//  ImportFieldPills.swift
//  AppViews
//

import AppShared
import DataModel
import Networking
import Persistence
import SwiftUI

extension DocumentStore {
  /// The fields ``ImportFieldPills`` shows. Those of an empty document depend on
  /// the server only: what holds the pills animates on them when it changes.
  func importFields(
    for document: ProtoDocument = ProtoDocument(), documents: Int = 1
  ) -> [DetailField] {
    DetailLayout.creation(
      DetailLayout.visible(
        selection: fieldSelection(for: .detail), customFields: customFields,
        canViewCustomFields: permissions.test(.view, for: .customField)),
      documents: documents,
      supportsCustomFields: repository.supports(feature: .customFieldsOnCreate),
      hasTags: !document.tags.isEmpty)
  }
}

/// The fields the user chose for the document detail screen, as far as they
/// can be set on a document that does not exist yet. A field sets
/// `activeField`;
/// ``SwiftUICore/View/importFieldSheets(editor:active:transitionNamespace:)``
/// presents its sheet, zooming out of the field.
struct ImportFieldPills<Editor: DocumentFieldEditor>: View
where Editor.Subject == ProtoDocument {
  let editor: Editor
  /// From ``AppShared/DocumentStore/importFields(for:documents:)``. The caller
  /// reads them, so that they change in the same update as the animation it
  /// puts around the pills.
  let fields: [DetailField]
  @Binding var activeField: ImportFieldEdit?
  let transitionNamespace: Namespace.ID
  /// Indents the tags, which have no background of their own, where the
  /// rounded corner of a list section would cut into them.
  var tagsInset: CGFloat = 0
  /// The fields in which the documents differ, which show that in place of a
  /// value.
  var varying: Set<PendingImportMetadata.SharedField> = []

  @Environment(DocumentStore.self) private var store

  private var variesLabel: AspectLabel { .text(String(localized: .imports(.fieldVaries))) }

  private func sharedLabel(_ field: PendingImportMetadata.SharedField, _ value: AspectLabel)
    -> AspectLabel
  {
    varying.contains(field) ? variesLabel : value
  }

  private func label<T: Named>(_ id: UInt?, in items: [UInt: T]) -> AspectLabel {
    guard let id else { return .notAssigned }
    guard let item = items[id] else { return .private }
    return .text(item.name)
  }

  private func pill(
    _ field: DetailField, _ edit: ImportFieldEdit, label: AspectLabel, showsName: Bool = true
  ) -> some View {
    EditableAspect(
      title: showsName ? field.localizedName(customFields: store.customFields) : nil,
      label: label,
      systemImage: field.systemImage(customFields: store.customFields),
      action: { activeField = edit },
      transitionID: edit.transitionID,
      namespace: transitionNamespace,
      wide: DetailLayout.isWide(field, customFields: store.customFields)
    )
  }

  private var customFieldsLabel: AspectLabel {
    let count = editor.document.customFields.count
    let name = String(localized: .customFields(.title))
    return .text(count > 0 ? "\(name) (\(count))" : name)
  }

  @ViewBuilder
  private func customFieldPill(_ id: UInt) -> some View {
    if let customField = store.customFields[id] {
      let field = DetailField.field(.customField(id))
      let rawValue = editor.document.customFields.first { $0.field == id }?.value
      if varying.contains(.customField(id)) {
        pill(field, .customField(id), label: variesLabel)
      } else {
        customFieldPill(id, customField, rawValue)
      }
    }
  }

  @ViewBuilder
  private func customFieldPill(
    _ id: UInt, _ customField: CustomField, _ rawValue: CustomFieldRawValue?
  ) -> some View {
    let field = DetailField.field(.customField(id))
    switch CustomFieldFormatter.current.display(customField, rawValue) {
    case .unset:
      pill(field, .customField(id), label: .notAssigned)
    case .text(let text), .longText(let text), .url(let text):
      pill(field, .customField(id), label: .text(text))
    case .boolean(let value):
      pill(
        field, .customField(id),
        label: .text(String(localized: value ? .app(.yes) : .app(.no))))
    case .documentLinks(let ids):
      LinkedDocumentsAspect(
        title: customField.name, ids: ids,
        systemImage: field.systemImage(customFields: store.customFields),
        action: { activeField = .customField(id) }, transitionID: .editor(field),
        namespace: transitionNamespace, accessory: .edit, open: nil)
    case .invalid:
      pill(field, .customField(id), label: .invalid)
    }
  }

  @ViewBuilder
  private func element(_ field: DetailField) -> some View {
    let document = editor.document
    switch field {
    case .field(.correspondent):
      pill(
        field, .correspondent,
        label: sharedLabel(.correspondent, label(document.correspondent, in: store.correspondents)))
    case .field(.documentType):
      pill(
        field, .documentType,
        label: sharedLabel(.documentType, label(document.documentType, in: store.documentTypes)))
    case .field(.created):
      pill(
        field, .created,
        label: sharedLabel(
          .created,
          document.created.map { .text(DocumentCell.dateFormatter.string(from: $0)) }
            ?? .notAssigned))
    case .field(.asn):
      pill(
        field, .asn,
        label: sharedLabel(
          .asn,
          document.asn.map { .text(String(localized: .app(.documentAsn($0)))) } ?? .notAssigned))
    case .field(.storagePath):
      pill(
        field, .storagePath,
        label: sharedLabel(.storagePath, label(document.storagePath, in: store.storagePaths)))
    case .field(.tags):
      DocumentTagsSection(
        tags: document.tags.map { store.tags[$0] },
        action: { activeField = .tags }, transitionID: .editor(.field(.tags)),
        namespace: transitionNamespace,
        emptyText: varying.contains(.tags) ? .imports(.fieldVaries) : .app(.createDocumentNoTags)
      )
      .padding(.leading, tagsInset)
      .accessibilityElement(children: .contain)
      .accessibilityLabel(Text(.app(.tags)))
    case .field(.customField(let id)):
      customFieldPill(id)
    case .customFieldsButton:
      pill(field, .customFields, label: customFieldsLabel, showsName: false)
    case .field:
      EmptyView()
    }
  }

  var body: some View {
    let customFields = store.customFields
    let isWide = { DetailLayout.isWide($0, customFields: customFields) }
    VStack(alignment: .leading, spacing: 12) {
      ForEach(DetailLayout.rows(fields, columns: 2, isWide: isWide), id: \.self) { row in
        HStack(alignment: .top, spacing: 12) {
          ForEach(row, id: \.self) { field in
            element(field)
              .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
          }
          if row.count == 1, !isWide(row[0]) {
            Color.clear.frame(minWidth: 0, maxWidth: .infinity, maxHeight: 0)
          }
        }
      }
    }
  }
}

private struct ImportFieldSheets<Editor: DocumentFieldEditor>: ViewModifier
where Editor.Subject == ProtoDocument {
  let editor: Editor
  @Binding var active: ImportFieldEdit?
  let transitionNamespace: Namespace.ID

  @Environment(DocumentStore.self) private var store
  @Environment(ConnectionManager.self) private var connectionManager
  @EnvironmentObject private var errorController: ErrorController

  @ViewBuilder
  private func sheet(for field: ImportFieldEdit) -> some View {
    switch field {
    case .title: TitleEditSheet(viewModel: editor)
    case .correspondent: CorrespondentEditSheet(viewModel: editor)
    case .documentType: DocumentTypeEditSheet(viewModel: editor)
    case .created: DateEditSheet(viewModel: editor)
    case .asn: AsnEditSheet(viewModel: editor)
    case .storagePath: StoragePathEditSheet(viewModel: editor)
    case .customFields: CustomFieldsEditSheet(viewModel: editor)
    case .customField(let id): CustomFieldsEditSheet(viewModel: editor, singleField: id)
    case .tags: TagsEditSheet(viewModel: editor)
    case .detailFields:
      NavigationStack {
        DetailFieldsView()
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              CancelIconButton()
            }
          }
      }
    }
  }

  func body(content: Content) -> some View {
    content
      .sheet(item: $active) { field in
        sheet(for: field)
          .sheetZoomTransition(sourceID: field.transitionID, in: transitionNamespace)
          .presentationDetents(field.detents)
          .environment(store)
          .environment(connectionManager)
          .environmentObject(errorController)
      }
  }
}

extension View {
  /// Presents the edit sheet of the field in `active`, zooming out of the
  /// element registered for it in `transitionNamespace`.
  func importFieldSheets<Editor: DocumentFieldEditor>(
    editor: Editor, active: Binding<ImportFieldEdit?>, transitionNamespace: Namespace.ID
  ) -> some View where Editor.Subject == ProtoDocument {
    modifier(
      ImportFieldSheets(
        editor: editor, active: active, transitionNamespace: transitionNamespace))
  }
}

/// Opens the choice of fields, as on the document screen.
struct DetailFieldsButton: View {
  let namespace: Namespace.ID
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: "slider.horizontal.3")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(width: 44, height: 44)
        .contentShape(.rect)
        .backport.matchedTransitionSource(id: TransitionID.sheet(.detailFields), in: namespace)
    }
    .buttonStyle(.plain)
    // Keeps the full tap target without making the header taller.
    .padding(.vertical, -14)
    .padding(.trailing, -8)
    .accessibilityLabel(Text(.app(.documentDetailCustomizeFields)))
  }
}
