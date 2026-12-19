//
//  ImportBulkEditSheet.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI
import os

/// Edits several drafts together: the choice between one PDF and separate
/// documents for photos, the fields they share, and one title per document.
/// A row's thumbnail opens the preview and its arrow the document's own sheet.
public struct ImportBulkEditSheet<Header: View>: View {
  @State private var editor: ImportBulkEditor
  let onSaved: ([PendingImport]) -> Void
  let onClose: (() -> Void)?
  let header: Header

  @Environment(DocumentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var errorController: ErrorController

  @State private var activeField: ImportFieldEdit?
  @State private var working = false
  @State private var showCloseDialog = false
  @State private var preview: Preview?
  @State private var ownSheet: ImportEditSession?

  private struct Preview: Identifiable {
    let id = UUID()
    let files: [ImportPagePreview.File]
  }

  /// - Parameters:
  ///   - onSaved: called with the drafts saved for upload.
  ///   - onClose: called in place of dismissing, where the sheet is not a
  ///     presentation of its own, as in the Share Extension.
  ///   - header: shown above the sections.
  public init(
    editor: ImportBulkEditor, onSaved: @escaping ([PendingImport]) -> Void = { _ in },
    onClose: (() -> Void)? = nil, @ViewBuilder header: () -> Header = { EmptyView() }
  ) {
    _editor = State(initialValue: editor)
    self.onSaved = onSaved
    self.onClose = onClose
    self.header = header()
  }

  private func finish() {
    if let onClose { onClose() } else { dismiss() }
  }

  private func run(_ work: @escaping () async throws -> Void) {
    guard !working else { return }
    working = true
    Task {
      defer { working = false }
      do {
        try await work()
      } catch {
        Logger.shared.error("Bulk edit of imports failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  private func saveAll() {
    run {
      let saved = editor.drafts
      try await editor.saveAll()
      Haptics.shared.notification(.success)
      onSaved(saved)
      finish()
    }
  }

  private func close() {
    if editor.isNew {
      showCloseDialog = true
    } else {
      keepAndClose()
    }
  }

  private func keepAndClose() {
    run {
      try await editor.persist()
      finish()
    }
  }

  private func openOwnSheet(_ draft: PendingImport) {
    run {
      try await editor.persist()
      ownSheet = try await ImportEditSession.editing(
        [draft.id], queue: editor.queue, store: store)
    }
  }

  private var grouping: Binding<Bool> {
    Binding(
      get: { editor.isCombined },
      set: { combined in run { try await editor.setCombined(combined) } })
  }

  private func title(of draft: PendingImport) -> Binding<String> {
    Binding(
      get: { editor.titles[draft.id] ?? "" },
      set: { editor.titles[draft.id] = $0 })
  }

  private func row(_ draft: PendingImport) -> some View {
    HStack(spacing: 12) {
      Button {
        preview = Preview(
          files: zip(editor.fileURLs(of: draft), draft.files).map {
            ImportPagePreview.File(url: $0, name: $1.originalFilename)
          })
      } label: {
        ImportThumbnail(
          url: editor.fileURLs(of: draft).first, size: CGSize(width: 40, height: 52))
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(.imports(.previewOpen)))

      VStack(alignment: .leading, spacing: 2) {
        TextField(
          String(localized: .imports(.bulkTitlePlaceholder)), text: title(of: draft),
          prompt: Text(draft.displayTitle))
        Text(ImportStatusText.extent(of: draft))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Button {
        openOwnSheet(draft)
      } label: {
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.tertiary)
          .frame(width: 32, height: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(.imports(.bulkOpenOwn)))
    }
  }

  private var navigationTitle: LocalizedStringResource {
    if editor.isNew, editor.drafts.count == 1 { return .app(.documentAdd) }
    return editor.isNew
      ? .imports(.bulkTitle(editor.drafts.count))
      : .imports(.bulkTitleDrafts(editor.drafts.count))
  }

  public var body: some View {
    NavigationStack {
      List {
        if Header.self != EmptyView.self {
          Section {
            header
              .listRowBackground(Color.clear)
              .listRowInsets(EdgeInsets())
          }
        }

        if editor.canChooseGrouping {
          Section {
            Picker(String(localized: .imports(.bulkGroupingLabel)), selection: grouping) {
              Text(.imports(.bulkGroupingOnePdf)).tag(true)
              Text(.imports(.bulkGroupingSeparate)).tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
          } header: {
            Text(.imports(.photosCount(editor.fileCount)))
          } footer: {
            Text(.imports(.bulkGroupingFooter))
          }
        }

        Section {
          ImportFieldPills(editor: editor, activeField: $activeField)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
        } header: {
          if editor.drafts.count > 1 {
            Text(.imports(.bulkSharedHeader(editor.drafts.count)))
          } else {
            Text(.app(.documentDetailFieldsHeader))
          }
        }

        Section {
          ForEach(editor.drafts) { draft in
            row(draft)
          }
        } header: {
          Text(
            editor.drafts.count > 1
              ? .imports(.bulkTitlesHeader) : .imports(.bulkTitleHeader))
        } footer: {
          if editor.drafts.count > 1 {
            Text(.imports(.bulkTitlesFooter))
          }
        }
      }
      .scrollDismissesKeyboard(.interactively)
      .animation(.default, value: editor.ids)
      .navigationTitle(Text(String(localized: navigationTitle)))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          CancelIconButton(action: close)
        }
        ToolbarItem(placement: .confirmationAction) {
          if working {
            ProgressView()
          } else {
            Button(
              String(
                localized: editor.drafts.count > 1 ? .imports(.bulkSaveAll) : .app(.save)),
              action: saveAll
            )
            .fontWeight(.semibold)
          }
        }
      }
    }
    .interactiveDismissDisabled(editor.isNew)
    .importFieldSheets(editor: editor, active: $activeField)
    .fullScreenCover(item: $preview) { preview in
      ImportQuickLook(files: preview.files)
    }
    .sheet(
      item: $ownSheet,
      onDismiss: {
        run {
          try await editor.reload()
          // Saved or discarded from its own sheet: nothing is left here.
          if editor.drafts.isEmpty { finish() }
        }
      }
    ) { session in
      AddDocumentSheet(session: session)
    }
    .confirmationDialog(
      Text(String(localized: .imports(.closeTitle(editor.drafts.count)))),
      isPresented: $showCloseDialog, titleVisibility: .visible
    ) {
      Button(String(localized: .imports(.closeKeep(editor.drafts.count)))) {
        keepAndClose()
      }
      Button(String(localized: .imports(.closeDiscard(editor.drafts.count))), role: .destructive) {
        run {
          try await editor.discardAll()
          finish()
        }
      }
      // Not a cancel action: the system hides that one where the dialog is a
      // popover.
      Button(String(localized: .imports(.closeContinue))) {}
    } message: {
      Text(.imports(.closeMessage))
    }
  }
}
