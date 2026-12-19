//
//  ImportFieldPills.swift
//  AppViews
//

import AppShared
import DataModel
import Networking
import SwiftUI

/// The fields of the document detail screen as pills, and the tags, for an
/// editor of a document that does not exist yet. A pill sets `activeField`;
/// ``SwiftUICore/View/importFieldSheets(editor:active:)`` presents its sheet.
struct ImportFieldPills<Editor: DocumentFieldEditor>: View
where Editor.Subject == ProtoDocument {
  let editor: Editor
  @Binding var activeField: ImportFieldEdit?

  @Environment(DocumentStore.self) private var store

  private func label<T: Named>(_ id: UInt?, in items: [UInt: T]) -> AspectLabel {
    guard let id else { return .notAssigned }
    guard let item = items[id] else { return .private }
    return .text(item.name)
  }

  private func pill(_ edit: ImportFieldEdit, label: AspectLabel, showsName: Bool = true)
    -> some View
  {
    EditableAspect(
      title: showsName ? edit.field.localizedName(customFields: store.customFields) : nil,
      label: label,
      systemImage: edit.field.systemImage(customFields: store.customFields),
      action: { activeField = edit }
    )
    .frame(minWidth: 0, maxWidth: .infinity)
  }

  private var customFieldsLabel: AspectLabel {
    let count = editor.document.customFields.count
    let name = String(localized: .customFields(.title))
    return .text(count > 0 ? "\(name) (\(count))" : name)
  }

  private var fields: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 12) {
        pill(.correspondent, label: label(editor.document.correspondent, in: store.correspondents))
        pill(.documentType, label: label(editor.document.documentType, in: store.documentTypes))
      }
      HStack(alignment: .top, spacing: 12) {
        pill(
          .created,
          label: editor.document.created.map { .text(DocumentCell.dateFormatter.string(from: $0)) }
            ?? .notAssigned)
        pill(
          .asn,
          label: editor.document.asn.map { .text(String(localized: .app(.documentAsn($0)))) }
            ?? .notAssigned)
      }
      HStack(alignment: .top, spacing: 12) {
        pill(.storagePath, label: label(editor.document.storagePath, in: store.storagePaths))
        if store.repository.supports(feature: .customFieldsOnCreate) {
          pill(.customFields, label: customFieldsLabel, showsName: false)
        } else {
          Color.clear.frame(minWidth: 0, maxWidth: .infinity, maxHeight: 0)
        }
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      fields

      DocumentTagsSection(
        tags: editor.document.tags.map { store.tags[$0] },
        action: { activeField = .tags }, transitionID: nil, namespace: nil
      )
      .accessibilityElement(children: .contain)
      .accessibilityLabel(Text(.app(.tags)))
    }
  }
}

private struct ImportFieldSheets<Editor: DocumentFieldEditor>: ViewModifier
where Editor.Subject == ProtoDocument {
  let editor: Editor
  @Binding var active: ImportFieldEdit?

  @Environment(DocumentStore.self) private var store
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
    case .tags: TagsEditSheet(viewModel: editor)
    }
  }

  func body(content: Content) -> some View {
    content
      .sheet(item: $active) { field in
        sheet(for: field)
          .presentationDetents(field.detents)
          .environment(store)
          .environmentObject(errorController)
      }
  }
}

extension View {
  /// Presents the edit sheet of the field in `active`.
  func importFieldSheets<Editor: DocumentFieldEditor>(
    editor: Editor, active: Binding<ImportFieldEdit?>
  ) -> some View where Editor.Subject == ProtoDocument {
    modifier(ImportFieldSheets(editor: editor, active: active))
  }
}
