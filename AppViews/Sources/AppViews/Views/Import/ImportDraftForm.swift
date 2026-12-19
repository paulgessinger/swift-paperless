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

          ImportFieldPills(editor: editor, activeField: $activeField)

          Toggle(isOn: originalFilename) {
            Text(.app(.documentUploadUseOriginalFilename))
          }
          .padding(.top, 4)
        }
        .padding(.horizontal)
      }
      .padding(.bottom)
    }
    .importFieldSheets(editor: editor, active: $activeField)
  }
}
