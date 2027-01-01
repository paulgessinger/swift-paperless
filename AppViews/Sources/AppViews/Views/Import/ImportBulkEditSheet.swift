//
//  ImportBulkEditSheet.swift
//  AppViews
//

import AppShared
import Common
import DataModel
import Persistence
import SwiftUI
import os

/// Edits several drafts together: the choice between one PDF and separate
/// documents for photos, the fields they share, and one title per document.
/// A row's thumbnail opens the preview, its menu the document on its own.
public struct ImportBulkEditSheet<Header: View>: View {
  @State private var editor: ImportBulkEditor
  let onSaved: ([PendingImport]) -> Void
  let onClose: (() -> Void)?
  let pushed: Bool
  let header: Header

  @Environment(DocumentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var errorController: ErrorController

  @State private var activeField: ImportFieldEdit?
  /// An operation is running; only those the user waits for show progress.
  @State private var working = false
  @State private var showsProgress = false
  @State private var isUploaded = false
  @FocusState private var focusedTitle: UUID?
  @State private var showCloseDialog = false
  /// The draft whose files are previewed.
  @State private var previewed: PendingImport?
  @State private var showPreview = false
  @State private var previewPage = 0
  /// The document opened on its own.
  @State private var opened: ImportDraftEditor?
  @Namespace private var namespace

  /// The inset of headers, footers, the tags and row content from the edge
  /// of the pills and cards.
  private let inset: CGFloat = 12

  @SchemeValue(
    light: Color(uiColor: .systemBackground),
    dark: Color(uiColor: .secondarySystemBackground))
  private var cardFill

  /// - Parameters:
  ///   - onSaved: called with the drafts saved for upload.
  ///   - onClose: called in place of dismissing, where the sheet is not a
  ///     presentation of its own, as in the Share Extension.
  ///   - pushed: shown in a navigation stack that is already there, with its
  ///     back button in place of the close button.
  ///   - header: shown above the sections.
  public init(
    editor: ImportBulkEditor, onSaved: @escaping ([PendingImport]) -> Void = { _ in },
    onClose: (() -> Void)? = nil, pushed: Bool = false,
    @ViewBuilder header: () -> Header = { EmptyView() }
  ) {
    _editor = State(initialValue: editor)
    self.onSaved = onSaved
    self.onClose = onClose
    self.pushed = pushed
    self.header = header()
  }

  private func finish() {
    if let onClose { onClose() } else { dismiss() }
  }

  /// Smaller images are being made, and the drafts do not know of them yet.
  private var isPreparing: Bool {
    editor.pendingReduction != nil || opened?.pendingReduction != nil
  }

  private func run(showsProgress: Bool = true, _ work: @escaping () async throws -> Void) {
    guard !working, !isPreparing else { return }
    working = true
    self.showsProgress = showsProgress
    Task {
      defer {
        working = false
        self.showsProgress = false
      }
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
      isUploaded = true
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

  private var keepForApp: (() -> Void)? {
    onClose == nil ? nil : { keepAndClose() }
  }

  private func open(_ draft: PendingImport) {
    run(showsProgress: false) {
      // Its form shows the shared fields and the title as edited so far.
      try await editor.persist()
      guard let current = editor.drafts.first(where: { $0.id == draft.id }) else { return }
      opened = ImportDraftEditor(
        store: store, imports: editor.queue.store, pending: current)
    }
  }

  /// The choice while the drafts are being combined or split, so the control
  /// does not jump back to the old one until that is done.
  @State private var pendingGrouping: Bool?
  @State private var showCombineTooLarge = false

  private var grouping: Binding<Bool> {
    Binding(
      get: { pendingGrouping ?? editor.isCombined },
      set: { combined in
        guard !working, !isPreparing else { return }
        // The app has the memory, and is where the alert sends the user.
        guard
          !combined || keepForApp == nil
            || ImportMemory.allows(.combining, on: editor.allFileURLs)
        else {
          showCombineTooLarge = true
          return
        }
        pendingGrouping = combined
        run(showsProgress: false) {
          defer { pendingGrouping = nil }
          try await editor.setCombined(combined)
        }
      })
  }

  private var previewFiles: [ImportPagePreview.File] {
    guard let previewed else { return [] }
    return zip(editor.fileURLs(of: previewed), previewed.files).map {
      ImportPagePreview.File(url: $0, name: $1.originalFilename)
    }
  }

  private func title(of draft: PendingImport) -> Binding<String> {
    Binding(
      get: { editor.title(of: draft) },
      set: { editor.setTitle($0, of: draft) })
  }

  /// One field a document will be uploaded with, as a chip in its row.
  private struct SummaryChip: View {
    /// The field's icon, or its name for a custom field, whose type icon
    /// says little on its own.
    enum Label {
      case icon(String)
      case name(String)
    }

    let label: Label
    let value: String
    /// The documents differ in this field, so it stands out.
    let differs: Bool

    var body: some View {
      HStack(spacing: 3) {
        switch label {
        case .icon(let name): Image(systemName: name).imageScale(.small)
        case .name(let name): Text(name).fontWeight(.semibold)
        }
        Text(value)
      }
      .lineLimit(1)
      .foregroundStyle(differs ? .primary : .secondary)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Color(uiColor: .tertiarySystemFill), in: .capsule)
    }
  }

  /// What a document will be uploaded with: each field that is set.
  private func summary(of draft: PendingImport) -> [SummaryChip] {
    let differing = editor.differing
    let metadata = draft.record.metadata
    var chips: [SummaryChip] = []
    func add(
      _ field: PendingImportMetadata.SharedField, _ label: SummaryChip.Label, _ value: String?
    ) {
      guard let value else { return }
      chips.append(SummaryChip(label: label, value: value, differs: differing.contains(field)))
    }
    func icon(_ field: DocumentField) -> SummaryChip.Label {
      .icon(field.systemImage(customFields: store.customFields))
    }
    add(.correspondent, icon(.correspondent), metadata.correspondent?.name)
    add(.documentType, icon(.documentType), metadata.documentType?.name)
    add(
      .created, icon(.created), metadata.created.map { DocumentCell.dateFormatter.string(from: $0) }
    )
    add(.storagePath, icon(.storagePath), metadata.storagePath?.name)
    add(.asn, icon(.asn), metadata.asn.map { String(localized: .app(.documentAsn($0))) })
    add(
      .tags, icon(.tags),
      metadata.tags.isEmpty ? nil : metadata.tags.map(\.name).joined(separator: ", "))
    for custom in metadata.customFields {
      let value: String? =
        switch custom.value {
        case .string(let text) where !text.isEmpty: text
        case .integer(let number): "\(number)"
        case .float(let number): number.formatted()
        case .boolean(let flag): String(localized: flag ? .app(.yes) : .app(.no))
        default: nil
        }
      // A field without a value shown here is listed by its name alone.
      if let value {
        add(.customField(custom.field.id), .name(custom.field.name), value)
      } else {
        add(.customField(custom.field.id), icon(.customField(custom.field.id)), custom.field.name)
      }
    }
    return chips
  }

  private func row(_ draft: PendingImport) -> some View {
    HStack(spacing: 12) {
      Button {
        previewed = draft
        previewPage = 0
        showPreview = true
      } label: {
        ImportThumbnail(
          url: editor.fileURLs(of: draft).first, size: CGSize(width: 40, height: 52)
        )
        .backport.matchedTransitionSource(id: Optional(draft.id), in: namespace)
      }
      .task(id: draft.files) {
        // Ready before the thumbnail is tapped.
        if draft.files.count == 1 {
          await ImportPreviewDocuments.prefetch(editor.fileURLs(of: draft).first)
        }
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(.imports(.previewOpen)))

      VStack(alignment: .leading, spacing: 2) {
        TitleWithAccessory {
          TextField(
            String(localized: .imports(.bulkTitlePlaceholder)), text: title(of: draft),
            prompt: Text(draft.displayTitle)
          )
          .focused($focusedTitle, equals: draft.id)
          if focusedTitle != draft.id {
            Image(systemName: "pencil")
              .font(.footnote.weight(.medium))
              .foregroundStyle(.secondary)
              .onTapGesture { focusedTitle = draft.id }
              .accessibilityHidden(true)
          }
        }
        let summary = summary(of: draft)
        if !summary.isEmpty {
          // Wraps between fields, never inside one.
          HFlow(itemSpacing: 4, rowSpacing: 4) {
            ForEach(summary.indices, id: \.self) { index in
              summary[index]
            }
          }
          .font(.caption)
        }
        Text(
          ImportStatusText.extent(
            of: draft, size: editor.queue.store.files.uploadSize(of: draft))
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .onTapGesture { open(draft) }
      }

      Menu {
        actions(for: draft)
      } label: {
        Image(systemName: "ellipsis")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
          .frame(width: 30, height: 30)
          .background(Color(uiColor: .tertiarySystemFill), in: .circle)
          .frame(width: 44, height: 52)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(.app(.more)))
    }
    .padding(.horizontal, inset)
    .padding(.vertical, 8)
    .background(cardFill)
    .contentShape(.contextMenuPreview, .rect(cornerRadius: 16))
    .contextMenu { actions(for: draft) }
  }

  @ViewBuilder
  private func actions(for draft: PendingImport) -> some View {
    Button {
      open(draft)
    } label: {
      Label(localized: .imports(.bulkOpenOwn), systemImage: "square.and.pencil")
    }
    Button {
      previewed = draft
      previewPage = 0
      showPreview = true
    } label: {
      Label(localized: .imports(.previewOpen), systemImage: "eye")
    }
    Button {
      // Focus set while the menu is still closing does not take.
      Task {
        try? await Task.sleep(for: .milliseconds(400))
        focusedTitle = draft.id
      }
    } label: {
      Label(localized: .imports(.bulkRowRename), systemImage: "character.cursor.ibeam")
    }
    if editor.drafts.count > 1 {
      Divider()
      Button(role: .destructive) {
        run(showsProgress: false) { try await editor.discard(draft.id) }
      } label: {
        Label(localized: .imports(.actionDiscardShort), systemImage: "trash")
      }
    }
  }

  /// A header and content as in a form, with the header on the inner edge.
  private func section<Content: View, SectionHeader: View>(
    @ViewBuilder content: () -> Content,
    @ViewBuilder header: () -> SectionHeader
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      header()
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, inset)
        .apply {
          if #available(iOS 26.0, *) {
            $0.bold()
          } else {
            $0.font(.footnote).textCase(.uppercase)
          }
        }
        .accessibilityAddTraits(.isHeader)
      content()
    }
  }

  /// What all documents get, and for photos whether they become one PDF.
  private var sharedCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(
          editor.drafts.count > 1
            ? .imports(.bulkSharedHeader(editor.drafts.count))
            : .app(.documentDetailFieldsHeader)
        )
        .font(.headline)
        // Swapped at once: a crossfade lays one text over the other.
        .animation(nil, value: editor.drafts.count)
        .accessibilityAddTraits(.isHeader)
        Spacer()
        DetailFieldsButton(namespace: namespace) { activeField = .detailFields }
      }
      .padding(.leading, 4)

      ImportFieldPills(
        editor: editor,
        fields: store.importFields(for: editor.document, documents: editor.drafts.count),
        activeField: $activeField, transitionNamespace: namespace, tagsInset: 4,
        varying: editor.differing)

      if editor.canChooseGrouping {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          Picker(String(localized: .imports(.bulkGroupingLabel)), selection: grouping) {
            Text(.imports(.bulkGroupingOnePdf)).tag(true)
            Text(.imports(.bulkGroupingSeparate)).tag(false)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .disabled(isPreparing)
          .alert(
            Text(String(localized: .imports(.combineTooLargeTitle))),
            isPresented: $showCombineTooLarge
          ) {
            if let keepForApp {
              Button(String(localized: .imports(.keepForLater)), action: keepForApp)
            }
            Button(String(localized: .app(.ok)), role: .cancel) {}
          } message: {
            Text(.imports(.combineTooLargeMessage))
          }
          // Both texts take their space, so switching does not change the
          // height before the drafts are combined or split.
          ZStack(alignment: .topLeading) {
            Text(.imports(.bulkGroupingFooterOnePdf))
              .opacity(editor.isCombined ? 1 : 0)
              .accessibilityHidden(!editor.isCombined)
            Text(.imports(.bulkGroupingFooterSeparate))
              .opacity(editor.isCombined ? 0 : 1)
              .accessibilityHidden(editor.isCombined)
          }
          .font(.footnote)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 4)
        }
      }

      if editor.drafts.contains(where: \.hasImages) {
        Divider()
        ImportImageSizeChoice(
          drafts: editor.drafts, files: editor.queue.store.files,
          pending: $editor.pendingReduction,
          setReduced: editor.setReducesImages
        )
        .padding(.horizontal, 4)
      }
    }
    .padding(12)
    .background(cardFill, in: cardShape)
  }

  private var cardShape: RoundedRectangle {
    if #available(iOS 26.0, *) {
      RoundedRectangle(cornerRadius: 23, style: .continuous)
    } else {
      RoundedRectangle(cornerRadius: 10)
    }
  }

  private func position(of draft: ImportDraftEditor) -> LocalizedStringResource {
    let index = editor.ids.firstIndex(of: draft.id) ?? 0
    return .imports(.bulkPosition(index + 1, editor.drafts.count))
  }

  private var navigationTitle: LocalizedStringResource {
    if editor.isNew, editor.drafts.count == 1 { return .app(.documentAdd) }
    return editor.isNew
      ? .imports(.bulkTitle(editor.drafts.count))
      : .imports(.bulkTitleDrafts(editor.drafts.count))
  }

  public var body: some View {
    if pushed {
      content
        .onDisappear {
          // The back button leaves without a step of its own, and a document
          // opened from a row pushes on top of the list.
          guard !isUploaded, opened == nil else { return }
          Task {
            do {
              try await editor.persist()
            } catch {
              Logger.shared.error("Keeping the bulk edit of imports failed: \(error)")
              errorController.push(error: error)
            }
          }
        }
    } else {
      NavigationStack { content }
        .interactiveDismissDisabled(editor.isNew)
        .environment(\.keepImportsForApp, keepForApp)
    }
  }

  /// Upload all, also on a document opened from the list, so the button stays
  /// in place while going back and forth.
  private var uploadItem: some ToolbarContent {
    ToolbarItem(placement: .confirmationAction) {
      if showsProgress || isPreparing {
        ProgressView()
      } else {
        Button(
          String(
            localized: editor.drafts.count > 1 ? .imports(.bulkUploadAll) : .imports(.upload)),
          action: saveAll
        )
        .fontWeight(.semibold)
      }
    }
  }

  private var content: some View {
    ScrollViewReader { proxy in
      ScrollView(.vertical) {
        VStack(alignment: .leading, spacing: 24) {
          if Header.self != EmptyView.self {
            header
          }

          VStack(alignment: .leading, spacing: 8) {
            sharedCard
            if editor.drafts.count > 1 {
              Text(.imports(.bulkSharedFooter))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, inset)
            }
          }

          section {
            VStack(spacing: 0) {
              ForEach(editor.rows) { row in
                VStack(spacing: 0) {
                  if row.id != editor.rows.first?.id {
                    // Lines up with the title, past the thumbnail.
                    Divider().padding(.leading, inset + 40 + 12)
                      .background(cardFill)
                  }
                  self.row(row.draft)
                }
              }
            }
            .clipShape(cardShape)
            // Only the list animates: the rest changes at once, so the
            // toolbar and the fields do not move while the rows do.
            .animation(.snappy(duration: 0.25), value: editor.rows.map(\.id))
          } header: {
            Text(
              editor.drafts.count > 1
                ? .imports(.bulkTitlesHeader) : .imports(.bulkTitleHeader)
            )
            // Swapped at once: a crossfade lays one text over the other.
            .animation(nil, value: editor.drafts.count)
          }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .animation(.default, value: store.importFields())
      }
      .onChange(of: focusedTitle) { _, id in
        // Above the keyboard, also when Rename in the menu focused it.
        guard let id else { return }
        withAnimation { proxy.scrollTo(editor.rowID(of: id), anchor: .center) }
      }
    }
    .background(Color(uiColor: .systemGroupedBackground))
    .scrollDismissesKeyboard(.interactively)
    .navigationTitle(Text(String(localized: navigationTitle)))
    .navigationBarTitleDisplayMode(.inline)
    .navigationDestination(item: $opened) { draft in
      ImportDraftForm(editor: draft)
        .navigationTitle(Text(position(of: draft)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { uploadItem }
        // The list reads the draft again on the way back.
        .navigationBarBackButtonHidden(isPreparing)
    }
    .onChange(of: opened) { _, opened in
      // Back in the list, which shows what was edited.
      if opened == nil { run(showsProgress: false) { try await editor.reload() } }
    }
    .toolbar {
      if !pushed {
        ToolbarItem(placement: .cancellationAction) {
          CancelIconButton(action: close)
            .disabled(isPreparing)
            // Anchored to the button that opens it.
            .confirmationDialog(
              Text(String(localized: .imports(.closeTitle(editor.drafts.count)))),
              isPresented: $showCloseDialog, titleVisibility: .visible
            ) {
              Button(String(localized: .imports(.closeKeep(editor.drafts.count)))) {
                keepAndClose()
              }
              Button(
                String(localized: .imports(.closeDiscard(editor.drafts.count))), role: .destructive
              ) {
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
      uploadItem
    }
    .importFieldSheets(
      editor: editor, active: $activeField, transitionNamespace: namespace
    )
    .importFilePreview(
      isPresented: $showPreview, files: previewFiles, page: $previewPage,
      sourceID: previewed?.id, in: namespace
    )
  }
}

/// A title field with an accessory right after its text rather than at the
/// end of the row. The field takes the rest of the width when the accessory is
/// left out, as while editing.
private struct TitleWithAccessory: Layout {
  var spacing: CGFloat = 6

  private func widths(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (CGFloat, CGFloat) {
    let available = proposal.width ?? .infinity
    guard subviews.count > 1 else { return (available, 0) }
    let accessory = subviews[1].sizeThatFits(.unspecified).width
    let title = subviews[0].sizeThatFits(.unspecified).width
    return (min(title, max(available - accessory - spacing, 0)), accessory)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let (title, _) = widths(proposal, subviews)
    let height =
      subviews.map {
        $0.sizeThatFits(ProposedViewSize(width: title, height: nil)).height
      }.max() ?? 0
    return CGSize(width: proposal.width ?? title, height: height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let (title, _) = widths(ProposedViewSize(width: bounds.width, height: nil), subviews)
    for (index, subview) in subviews.enumerated() {
      let x = index == 0 ? bounds.minX : bounds.minX + title + spacing
      let width = index == 0 ? title : nil
      subview.place(
        at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
        proposal: ProposedViewSize(width: width, height: nil))
    }
  }
}
