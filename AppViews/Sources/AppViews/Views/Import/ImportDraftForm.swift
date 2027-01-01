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
enum ImportFieldEdit: Hashable, Identifiable {
  case title, correspondent, documentType, created, asn, storagePath, customFields, tags
  case customField(UInt)
  /// Which fields the document screen, and so this form, shows.
  case detailFields

  var id: Self { self }

  var detents: Set<PresentationDetent> {
    switch self {
    // The text field takes focus on appear, which makes the sheet full height.
    case .title: [.large]
    case .asn, .created: [.fraction(0.3), .medium]
    case .detailFields: [.large]
    default: [.medium, .large]
    }
  }

  var transitionID: TransitionID {
    switch self {
    case .title: .editor(.field(.title))
    case .correspondent: .editor(.field(.correspondent))
    case .documentType: .editor(.field(.documentType))
    case .created: .editor(.field(.created))
    case .asn: .editor(.field(.asn))
    case .storagePath: .editor(.field(.storagePath))
    case .customFields: .editor(.customFieldsButton)
    case .customField(let id): .editor(.field(.customField(id)))
    case .tags: .editor(.field(.tags))
    case .detailFields: .sheet(.detailFields)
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
  @Namespace private var namespace

  /// - Parameter header: shown between the file line and the fields, for the
  ///   Share Extension's server and upload state.
  public init(editor: ImportDraftEditor, @ViewBuilder header: () -> Header = { EmptyView() }) {
    self.editor = editor
    self.header = header()
  }

  private var document: ProtoDocument { editor.document }

  /// The file's name, or how many photos or scanned pages make up the
  /// document, then pages and size.
  private var fileLine: String {
    let pending = editor.pending
    return ImportStatusText.joined([
      pending.files.count == 1
        ? pending.files[0].originalFilename
        : String(
          localized: pending.isScan
            ? .app(.pages(pending.files.count)) : .imports(.photosCount(pending.files.count))),
      pending.files.count == 1
        ? pending.pageCount.map { String(localized: .app(.pages($0))) } : nil,
      ImportStatusText.size(editor.imports.files.uploadSize(of: pending)),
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
              transitionID: ImportFieldEdit.title.transitionID, namespace: namespace,
              action: { activeField = .title }
            )
            .opacity(document.title.isEmpty ? 0.5 : 1)

            Label(fileLine, systemImage: "doc")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }

          header

          HStack {
            Text(.app(.documentDetailFieldsHeader))
              .font(.caption2)
              .fontWeight(.semibold)
              .textCase(.uppercase)
              .foregroundStyle(.secondary)
              .accessibilityAddTraits(.isHeader)

            Spacer()

            DetailFieldsButton(namespace: namespace) { activeField = .detailFields }
          }
          .padding(.bottom, -6)

          ImportFieldPills(
            editor: editor, fields: store.importFields(for: document),
            activeField: $activeField, transitionNamespace: namespace)

          ImportImageSizeChoice(
            drafts: [editor.pending], files: editor.imports.files,
            pending: Bindable(editor).pendingReduction,
            setReduced: editor.setReducesImages
          )
          .padding(.top, 4)

          Toggle(isOn: originalFilename) {
            Text(.app(.documentUploadUseOriginalFilename))
          }
          .padding(.top, 4)
        }
        .padding(.horizontal)
      }
      .padding(.bottom)
      .animation(.default, value: store.importFields())
    }
    .importFieldSheets(
      editor: editor, active: $activeField, transitionNamespace: namespace)
  }
}
