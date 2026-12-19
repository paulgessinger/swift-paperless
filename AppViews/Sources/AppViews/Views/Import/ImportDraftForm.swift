//
//  ImportDraftForm.swift
//  AppViews
//

import AppShared
import DataModel
import Networking
import Persistence
import SwiftUI

/// The fields of a draft that have an editor of their own.
enum ImportFieldEdit: String, Identifiable {
  case title, correspondent, documentType, created, asn, storagePath, customFields, tags

  var id: String { rawValue }

  var detents: Set<PresentationDetent> {
    switch self {
    // The text field takes focus on appear, which makes the sheet full height.
    case .title: [.large]
    case .asn, .created: [.fraction(0.3), .medium]
    default: [.medium, .large]
    }
  }

  var field: DetailField {
    switch self {
    case .title: .field(.title)
    case .correspondent: .field(.correspondent)
    case .documentType: .field(.documentType)
    case .created: .field(.created)
    case .asn: .field(.asn)
    case .storagePath: .field(.storagePath)
    case .customFields: .customFieldsButton
    case .tags: .field(.tags)
    }
  }
}

/// One draft in the layout of the document detail screen: the page preview,
/// the title, the file, the fields as pills, the tags and the filename
/// choice. Each field opens its edit sheet.
public struct ImportDraftForm<Header: View>: View {
  @Bindable var editor: ImportDraftEditor
  let header: Header

  @Environment(DocumentStore.self) private var store
  @EnvironmentObject private var errorController: ErrorController

  @State private var activeField: ImportFieldEdit?

  /// - Parameter header: shown between the file line and the fields, for the
  ///   Share Extension's server and upload state.
  public init(editor: ImportDraftEditor, @ViewBuilder header: () -> Header = { EmptyView() }) {
    self.editor = editor
    self.header = header()
  }

  private var document: ProtoDocument { editor.document }

  /// The file's name, or how many photos make up the document, then pages
  /// and size.
  private var fileLine: String {
    let pending = editor.pending
    return ImportStatusText.joined([
      pending.files.count == 1
        ? pending.files[0].originalFilename
        : String(localized: .imports(.photosCount(pending.files.count))),
      pending.files.count == 1
        ? pending.pageCount.map { String(localized: .app(.pages($0))) } : nil,
      ImportStatusText.size(pending.byteSize),
    ])
  }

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
    let count = document.customFields.count
    let name = String(localized: .customFields(.title))
    return .text(count > 0 ? "\(name) (\(count))" : name)
  }

  private var fields: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 12) {
        pill(.correspondent, label: label(document.correspondent, in: store.correspondents))
        pill(.documentType, label: label(document.documentType, in: store.documentTypes))
      }
      HStack(alignment: .top, spacing: 12) {
        pill(
          .created,
          label: document.created.map { .text(DocumentCell.dateFormatter.string(from: $0)) }
            ?? .notAssigned)
        pill(
          .asn,
          label: document.asn.map { .text(String(localized: .app(.documentAsn($0)))) }
            ?? .notAssigned)
      }
      HStack(alignment: .top, spacing: 12) {
        pill(.storagePath, label: label(document.storagePath, in: store.storagePaths))
        if store.repository.supports(feature: .customFieldsOnCreate) {
          pill(.customFields, label: customFieldsLabel, showsName: false)
        } else {
          Color.clear.frame(minWidth: 0, maxWidth: .infinity, maxHeight: 0)
        }
      }
    }
  }

  private var originalFilename: Binding<Bool> {
    Binding(
      get: { editor.useOriginalFilename },
      set: { value in
        Task {
          do {
            try await editor.setUseOriginalFilename(value)
          } catch {
            errorController.push(error: error)
          }
        }
      })
  }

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

  public var body: some View {
    ScrollView(.vertical) {
      VStack(alignment: .leading, spacing: 16) {
        ImportPagePreview(files: editor.previewFiles)

        VStack(alignment: .leading, spacing: 16) {
          VStack(alignment: .leading, spacing: 6) {
            DocumentTitleView(
              title: document.title.isEmpty ? editor.pending.displayTitle : document.title,
              transitionID: nil, namespace: nil, action: { activeField = .title }
            )
            .opacity(document.title.isEmpty ? 0.5 : 1)

            Label(fileLine, systemImage: "doc")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }

          header

          Text(.app(.documentDetailFieldsHeader))
            .font(.caption2)
            .fontWeight(.semibold)
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            .padding(.bottom, -6)

          fields

          DocumentTagsSection(
            tags: document.tags.map { store.tags[$0] },
            action: { activeField = .tags }, transitionID: nil, namespace: nil
          )
          .accessibilityElement(children: .contain)
          .accessibilityLabel(Text(.app(.tags)))

          Toggle(isOn: originalFilename) {
            Text(.app(.documentUploadUseOriginalFilename))
          }
          .padding(.top, 4)
        }
        .padding(.horizontal)
      }
      .padding(.bottom)
    }
    .sheet(item: $activeField) { field in
      sheet(for: field)
        .presentationDetents(field.detents)
        .environment(store)
        .environmentObject(errorController)
    }
  }
}
