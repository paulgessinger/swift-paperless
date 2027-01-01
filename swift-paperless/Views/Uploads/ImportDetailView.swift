//
//  ImportDetailView.swift
//  swift-paperless
//

import AppShared
import AppViews
import DataModel
import Networking
import Persistence
import SwiftUI
import os

/// One pending import: where it is between this device and the server, what
/// it was sent with, and what can be done about it.
struct ImportDetailView: View {
  let importID: UUID
  @Binding var navPath: [NavigationState]
  /// Opens imports in the add document sheet.
  let edit: ([UUID]) -> Void

  @Environment(DocumentStore.self) private var store
  @Environment(ImportActivityModel.self) private var activity: ImportActivityModel?
  @Environment(\.importQueue) private var queue
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var errorController: ErrorController

  /// The document a rejected duplicate was compared with.
  @State private var existing: Document?
  /// The document a finished import became.
  @State private var added: Document?
  @State private var opening: Task<Void, Never>?

  private var item: ImportActivityItem? {
    guard let activity else { return nil }
    for section in ImportActivitySnapshot.Section.displayOrder {
      if let item = activity.snapshot[section].first(where: { $0.id == importID }) {
        return item
      }
    }
    return nil
  }

  var body: some View {
    Group {
      if let item {
        let pending = item.pending
        ImportDetailContent(
          item: item, pending: pending, existing: existing, added: added,
          thumbnailURL: thumbnailURL(pending), uploadSize: uploadSize(pending),
          isActiveServer: item.serverID == store.activeServerID,
          perform: { perform($0, pending: pending) })
      } else {
        ContentUnavailableView(
          String(localized: .imports(.uploadsEmptyTitle)), systemImage: "tray")
      }
    }
    .navigationTitle(Text(.imports(.detailTitle)))
    .navigationBarTitleDisplayMode(.inline)
    // Discarded here or dismissed elsewhere: there is nothing left to show.
    .onChange(of: item == nil) { _, gone in
      if gone { dismiss() }
    }
    .onDisappear { opening?.cancel() }
    .task(id: item?.pending.record.duplicateOf) {
      guard let item, item.serverID == store.activeServerID,
        case .duplicate(let id) = item.attention
      else { return }
      existing = try? await store.document(id: id)
    }
    // The files are deleted once the server has them, so its thumbnail is
    // what is left to show.
    .task(id: item?.pending.record.documentId) {
      guard let item, item.serverID == store.activeServerID,
        let id = item.pending.record.documentId
      else { return }
      added = try? await store.document(id: id)
    }
  }

  private func thumbnailURL(_ pending: PendingImport) -> URL? {
    guard let file = pending.files.first, let files = queue?.store.files else { return nil }
    let url = files.url(for: file)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  /// `nil` once smaller images are uploaded, as their size went with the files.
  private func uploadSize(_ pending: PendingImport) -> Int64? {
    guard pending.isReduced else { return pending.byteSize }
    return pending.record.state == .consumed ? nil : queue?.store.files.uploadSize(of: pending)
  }

  private func perform(_ action: ImportDetailContent.Action, pending: PendingImport) {
    switch action {
    case .discard:
      run { try await queue?.discard([importID], in: PendingImportRecord.State.unsent) }
    case .remove:
      run { try await queue?.discard([importID], in: [.accepted, .consumed]) }
    case .retry:
      run { try await queue?.retry(importID) }
    case .edit:
      edit([importID])
    case .open(let id):
      open(document: id)
    }
  }

  private func run(_ work: @escaping () async throws -> Void) {
    Task {
      do {
        try await work()
      } catch {
        Logger.shared.error("Import action failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  private func open(document id: UInt) {
    guard opening == nil else { return }
    opening = Task {
      defer { opening = nil }
      do {
        // Already loaded for the thumbnail or the comparison, as a rule.
        var document = [added, existing].compactMap(\.self).first { $0.id == id }
        if document == nil {
          document = try await store.document(id: id)
        }
        // The screen was left meanwhile.
        guard !Task.isCancelled else { return }
        guard let document else {
          errorController.push(message: String(localized: .tasks(.missingDocument(String(id)))))
          return
        }
        store.preloadThumbnail(for: document)
        navPath.append(.detail(document: document))
      } catch {
        guard !Task.isCancelled else { return }
        errorController.push(readError: error)
      }
    }
  }
}

/// The import screen's content, apart from how its actions are carried out.
struct ImportDetailContent: View {
  enum Action {
    case retry
    /// Back to a draft.
    case edit
    /// Deletes an import the server does not have.
    case discard
    /// Removes an import that needs nothing more here.
    case remove
    case open(UInt)
  }

  let item: ImportActivityItem
  let pending: PendingImport
  let existing: Document?
  let added: Document?
  let thumbnailURL: URL?
  let uploadSize: Int64?
  let isActiveServer: Bool
  let perform: (Action) -> Void

  @Environment(DocumentStore.self) private var store
  @Environment(\.displayScale) private var displayScale
  @ScaledMetric(relativeTo: .body) private var stepSymbolSize: CGFloat = 21

  @State private var showDiscardConfirmation = false
  @State private var showClearConfirmation = false

  private var record: PendingImportRecord { pending.record }
  private var reason: ImportFailureReason? { ImportFailureReason(pending) }

  // MARK: Header

  private var chip: (text: String, color: Color) {
    switch item.attention {
    case .signIn: return (String(localized: .imports(.statusSignIn)), .orange)
    case .failed:
      return (
        String(localized: .imports(.chipUploadFailedAttempts(record.attemptCount))), .red
      )
    case .duplicate: return (String(localized: .imports(.chipRejectedDuplicate)), .red)
    case .rejected: return (String(localized: .imports(.chipRejected)), .red)
    case .unconfirmed: return (String(localized: .imports(.chipUnconfirmed)), .orange)
    case nil: break
    }
    switch record.state {
    case .draft: return (String(localized: .imports(.chipDraft)), .secondary)
    case .queued: return (String(localized: .imports(.chipWaiting)), .secondary)
    case .uploading: return (String(localized: .imports(.chipUploading)), .accentColor)
    case .accepted: return (String(localized: .imports(.chipProcessing)), .blue)
    case .consumed: return (String(localized: .imports(.chipAdded)), .green)
    case .failed: return (String(localized: .imports(.statusUploadFailed)), .red)
    case .rejected: return (String(localized: .imports(.chipRejected)), .red)
    }
  }

  @ViewBuilder
  private var thumbnail: some View {
    if thumbnailURL == nil, let added {
      let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
      DocumentPreviewImage(store: store, document: added)
        .clipShape(shape)
        .overlay {
          shape.strokeBorder(Color.primary.opacity(0.15), lineWidth: 1 / displayScale)
        }
        .frame(width: 52, height: 68)
        .accessibilityHidden(true)
    } else {
      ImportThumbnail(url: thumbnailURL)
    }
  }

  private var header: some View {
    HStack(spacing: 14) {
      thumbnail
      VStack(alignment: .leading, spacing: 3) {
        Text(pending.files.count == 1 ? pending.files[0].originalFilename : pending.displayTitle)
          .fontWeight(.semibold)
        Text(
          ImportStatusText.joined([
            uploadSize.map(ImportStatusText.size),
            pending.pageCount.flatMap { $0 > 1 ? String(localized: .app(.pages($0))) : nil },
            ImportStatusText.origin(of: record),
          ])
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)
        let chip = chip
        Text(chip.text)
          .font(.footnote.weight(.semibold))
          .foregroundStyle(chip.color)
          .padding(.horizontal, 10)
          .padding(.vertical, 3)
          .background(Capsule().fill(chip.color.opacity(0.15)))
          .padding(.top, 3)
      }
    }
    .accessibilityElement(children: .combine)
  }

  // MARK: Timeline

  private struct Step: Identifiable {
    enum Status {
      case done, active, failed, pending

      var symbol: (name: String, color: Color) {
        switch self {
        case .done: ("checkmark.circle.fill", .green)
        case .active: ("circle.dotted.circle", .blue)
        case .failed: ("exclamationmark.circle.fill", .red)
        case .pending: ("circle", .secondary)
        }
      }
    }

    let id: Int
    let status: Status
    let title: String
    var detail: String?
    /// An explanation under the detail, in the failure colour.
    var message: String?
    var hint: String?
    var progress: Double?
  }

  private func stamp(_ date: Date?) -> String? {
    date.map { $0.formatted(date: .abbreviated, time: .shortened) }
  }

  private var uploadStep: Step {
    let title: LocalizedStringResource
    var step: Step
    switch record.state {
    case .draft:
      step = Step(
        id: 1, status: .pending, title: String(localized: .imports(.stepUpload)),
        detail: String(localized: .imports(.stepNotStarted)))
    case .queued:
      step = Step(
        id: 1, status: .active, title: String(localized: .imports(.chipWaiting)),
        detail: reason.map(ImportStatusText.reason))
    case .uploading:
      title = .imports(.chipUploading)
      step = Step(
        id: 1, status: .active, title: String(localized: title),
        detail: item.progress.map {
          String(
            localized: .imports(
              .statusUploadingProgress(
                ImportStatusText.size($0.sentBytes), ImportStatusText.size($0.totalBytes))))
        }, progress: item.uploadFraction)
    case .failed:
      step = Step(
        id: 1, status: .failed, title: String(localized: .imports(.statusUploadFailed)),
        detail: ImportStatusText.joined([stamp(record.uploadStartedAt)]),
        message: reason.map(ImportStatusText.reason), hint: reason.flatMap(ImportStatusText.hint))
      // The server's own words, where the reason above does not say more.
      if case .serverStatus = reason, let message = record.errorMessage, !message.isEmpty {
        step.hint = message
      }
    case .accepted, .consumed, .rejected:
      step = Step(
        id: 1, status: .done, title: String(localized: .imports(.stepUploaded)),
        detail: stamp(record.acceptedAt))
    }
    return step
  }

  private var processingStep: Step {
    let title = String(localized: .imports(.sectionProcessing))
    switch record.state {
    case .accepted:
      if item.attention == .unconfirmed {
        return Step(
          id: 2, status: .failed, title: title,
          detail: String(localized: .imports(.chipUnconfirmed)),
          hint: String(localized: .imports(.unconfirmedExplanation)))
      }
      return Step(id: 2, status: .active, title: title, detail: item.task?.status.name)
    case .consumed:
      return Step(
        id: 2, status: .done, title: String(localized: .imports(.stepProcessed)),
        detail: stamp(record.finishedAt))
    case .rejected:
      return Step(
        id: 2, status: .failed, title: String(localized: .imports(.stepProcessingFailed)),
        detail: stamp(record.finishedAt), message: reason.map(ImportStatusText.reason),
        hint: reason == .processing ? record.errorMessage : nil)
    default:
      return Step(
        id: 2, status: .pending, title: title,
        detail: String(localized: .imports(.stepNotStarted)))
    }
  }

  private var steps: [Step] {
    [
      Step(
        id: 0, status: .done, title: String(localized: .imports(.stepSaved)),
        detail: stamp(record.createdAt)),
      uploadStep,
      processingStep,
      record.documentId.map {
        Step(
          id: 3, status: .done, title: String(localized: .imports(.statusAdded(Int($0)))),
          detail: record.duplicateOf.map {
            String(localized: .imports(.statusDuplicateOf(Int($0))))
          })
      }
        ?? Step(
          id: 3, status: .pending, title: String(localized: .imports(.stepDocument)),
          detail: String(localized: .imports(.stepDocumentPending))),
    ]
  }

  private func stepRow(_ step: Step, isLast: Bool) -> some View {
    HStack(alignment: .top, spacing: 12) {
      let symbol = step.status.symbol
      Image(systemName: symbol.name)
        .resizable()
        .scaledToFit()
        .foregroundStyle(symbol.color)
        .frame(width: stepSymbolSize, height: stepSymbolSize)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 2) {
        Text(step.title)
          .fontWeight(step.status == .pending ? .regular : .semibold)
          .foregroundStyle(step.status == .pending ? .secondary : .primary)
        if let detail = step.detail, !detail.isEmpty {
          Text(detail)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        if let progress = step.progress {
          ProgressView(value: progress)
            .padding(.top, 6)
        }
        if let message = step.message {
          Text(message)
            .font(.subheadline)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 4)
        }
        if let hint = step.hint {
          Text(hint)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.bottom, isLast ? 0 : 16)
    }
    // Behind the row, so that it spans the row's final height with the same
    // gap to both symbols, however the text wraps.
    .background(alignment: .leading) {
      if !isLast {
        Capsule()
          .fill(Color(.separator))
          .frame(width: 2)
          .frame(width: stepSymbolSize)
          .padding(.top, stepSymbolSize + 4)
          .padding(.bottom, 4)
          .accessibilityHidden(true)
      }
    }
    .accessibilityElement(children: .combine)
  }

  // MARK: Metadata

  private var metadata: PendingImportMetadata { record.metadata }

  private func name(_ reference: PendingImportMetadata.Reference?) -> String {
    reference?.name ?? String(localized: .imports(.valueNotAssigned))
  }

  private func date(_ date: Date?) -> String {
    date.map { DocumentCell.dateFormatter.string(from: $0) }
      ?? String(localized: .imports(.valueNotAssigned))
  }

  @ViewBuilder
  private var sentRows: some View {
    LabeledContent(String(localized: .app(.title)), value: pending.displayTitle)
    LabeledContent(String(localized: .app(.correspondent)), value: name(metadata.correspondent))
    LabeledContent(String(localized: .app(.documentType)), value: name(metadata.documentType))
    if metadata.storagePath != nil {
      LabeledContent(String(localized: .app(.storagePath)), value: name(metadata.storagePath))
    }
    LabeledContent {
      if metadata.tags.isEmpty {
        Text(.imports(.valueNotAssigned))
      } else {
        TagsView(tags: metadata.tags.map { tag($0) })
      }
    } label: {
      Text(.app(.tags))
    }
    LabeledContent(String(localized: .imports(.fieldCreated)), value: date(metadata.created))
    if let asn = metadata.asn {
      LabeledContent(String(localized: .app(.asn)), value: String(asn))
    }
    if !metadata.customFields.isEmpty {
      LabeledContent(
        String(localized: .customFields(.title)),
        value: metadata.customFields.map(\.field.name).formatted(.list(type: .and)))
    }
    if pending.hasImages {
      LabeledContent(
        String(localized: .imports(.imageSizeLabel)),
        value: String(
          localized: pending.isReduced
            ? .imports(.imageSizeSmaller) : .imports(.imageSizeOriginal)))
    }
    if let filename = record.uploadFilename {
      LabeledContent(String(localized: .imports(.fieldFilename)), value: filename)
    }
  }

  /// The tag as the store has it, or one made from the name it was sent with
  /// if it is gone.
  private func tag(_ reference: PendingImportMetadata.Reference) -> Tag {
    (isActiveServer ? store.tags[reference.id] : nil)
      ?? Tag(
        id: reference.id, isInboxTag: false, name: reference.name, slug: "",
        color: Color.gray.hex, match: "", matchingAlgorithm: .auto, isInsensitive: true)
  }

  // MARK: Duplicate

  private struct Comparison: Identifiable {
    let id: String
    let label: String
    let ours: String
    let theirs: String

    var differs: Bool { ours != theirs }
  }

  private func comparisons(with existing: Document) -> [Comparison] {
    let none = String(localized: .imports(.valueNotAssigned))
    func named<T: Named>(_ id: UInt?, in items: [UInt: T]) -> String {
      id.flatMap { items[$0]?.name } ?? none
    }
    func tags(_ names: [String]) -> String {
      names.isEmpty ? none : names.sorted().formatted(.list(type: .and, width: .narrow))
    }
    return [
      Comparison(
        id: "title", label: String(localized: .app(.title)), ours: pending.displayTitle,
        theirs: existing.title),
      Comparison(
        id: "correspondent", label: String(localized: .app(.correspondent)),
        ours: name(metadata.correspondent),
        theirs: named(existing.correspondent, in: store.correspondents)),
      Comparison(
        id: "type", label: String(localized: .app(.documentType)),
        ours: name(metadata.documentType),
        theirs: named(existing.documentType, in: store.documentTypes)),
      Comparison(
        id: "tags", label: String(localized: .app(.tags)), ours: tags(metadata.tags.map(\.name)),
        theirs: tags(existing.tags.compactMap { store.tags[$0]?.name })),
      Comparison(
        id: "created", label: String(localized: .imports(.fieldCreated)),
        ours: date(metadata.created), theirs: date(existing.created)),
    ]
  }

  @ViewBuilder
  private func duplicateSections(of id: UInt) -> some View {
    Section {
      Text(
        existing.map { .imports(.duplicateExplanation(Int(id), $0.title)) }
          ?? .imports(.duplicateExplanationNoTitle(Int(id)))
      )
      .font(.subheadline)
    }
    if let existing {
      Section {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 0) {
          GridRow {
            Text(verbatim: "")
            Text(.imports(.duplicateColumnImport))
            Text(.imports(.duplicateColumnExisting))
          }
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .textCase(.uppercase)
          .padding(.vertical, 8)
          ForEach(comparisons(with: existing)) { row in
            Divider()
            GridRow(alignment: .top) {
              Text(row.label)
                .foregroundStyle(.secondary)
              Text(row.ours)
                .fontWeight(row.differs ? .semibold : .regular)
                .accessibilityLabel(
                  "\(String(localized: .imports(.duplicateColumnImport))): \(row.ours)")
              Text(row.theirs)
                .accessibilityLabel(
                  "\(String(localized: .imports(.duplicateColumnExisting))): \(row.theirs)")
            }
            .font(.subheadline)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(row.differs ? Color.yellow.opacity(0.18) : Color.clear)
            .accessibilityElement(children: .combine)
          }
        }
      } header: {
        Text(.imports(.duplicateCompareHeader(Int(id))))
      } footer: {
        Text(.imports(.duplicateFooter))
      }
    }
  }

  // MARK: Actions

  private func primary(_ title: LocalizedStringResource, _ action: Action) -> some View {
    Button {
      perform(action)
    } label: {
      Text(title)
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }
    .buttonStyle(.borderedProminent)
    .buttonBorderShape(.capsule)
  }

  private func secondary(_ title: LocalizedStringResource, _ action: Action) -> some View {
    Button {
      perform(action)
    } label: {
      Text(title)
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }
    .buttonStyle(.bordered)
    .buttonBorderShape(.capsule)
  }

  private var discardButton: some View {
    Button(role: .destructive) {
      showDiscardConfirmation = true
    } label: {
      Text(.imports(.actionDiscard))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }
    .buttonStyle(.borderless)
    // Anchored to the button that opens it.
    .confirmationDialog(
      String(localized: .imports(.discardConfirmTitle)), isPresented: $showDiscardConfirmation,
      titleVisibility: .visible
    ) {
      Button(String(localized: .imports(.actionDiscard)), role: .destructive) {
        perform(.discard)
      }
    } message: {
      Text(.imports(.discardConfirmMessage))
    }
  }

  /// Asks first if the server has not confirmed the import.
  private var clearButton: some View {
    Button(String(localized: .imports(.actionRemove))) {
      if record.state == .consumed {
        perform(.remove)
      } else {
        showClearConfirmation = true
      }
    }
    .confirmationDialog(
      String(localized: .imports(.clearUnconfirmedTitle)), isPresented: $showClearConfirmation,
      titleVisibility: .visible
    ) {
      Button(String(localized: .imports(.actionRemove)), role: .destructive) {
        perform(.remove)
      }
    } message: {
      Text(.imports(.clearUnconfirmedMessage))
    }
  }

  @ViewBuilder
  private var actions: some View {
    if case .duplicate(let id) = item.attention {
      if isActiveServer {
        primary(.imports(.actionOpenExisting(Int(id))), .open(id))
      }
      discardButton
    } else {
      switch record.state {
      case .failed, .rejected:
        primary(.imports(.actionRetryUpload), .retry)
        if isActiveServer {
          secondary(.imports(.actionEditBeforeRetry), .edit)
        }
        discardButton
      case .uploading:
        discardButton
      case .draft, .queued:
        if isActiveServer {
          secondary(.imports(.actionEdit), .edit)
        }
        discardButton
      case .accepted, .consumed:
        EmptyView()
      }
    }
  }

  /// Whether the import can be cleared: it is finished, or the server has
  /// reported no result for too long.
  private var isRemovable: Bool {
    record.state == .consumed || item.attention == .unconfirmed
  }

  /// A row of buttons without a card. The vertical inset keeps a capsule out
  /// of the row's rounded corners, which would clip it.
  private func buttonSection(@ViewBuilder _ buttons: () -> some View) -> some View {
    Section {
      VStack(spacing: 10) {
        buttons()
      }
      .listRowBackground(Color.clear)
      .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
    }
  }

  var body: some View {
    List {
      Section {
        header
      }

      if case .duplicate(let id) = item.attention {
        duplicateSections(of: id)
      } else {
        Section {
          let steps = steps
          VStack(alignment: .leading, spacing: 0) {
            ForEach(steps) { step in
              stepRow(step, isLast: step.id == steps.last?.id)
            }
          }
          .padding(.vertical, 6)
        } header: {
          Text(.imports(.sectionProgress))
        }

        if record.state == .consumed, let id = record.documentId, isActiveServer {
          buttonSection {
            primary(.imports(.actionOpenDocument), .open(id))
          }
        }
      }

      Section {
        sentRows
      } header: {
        Text(
          PendingImportRecord.State.unsent.contains(record.state)
            ? .imports(.sectionWillSend) : .imports(.sectionSent))
      }

      if PendingImportRecord.State.unsent.contains(record.state) {
        buttonSection { actions }
      }
    }
    .toolbar {
      if isRemovable {
        ToolbarItem(placement: .topBarTrailing) {
          clearButton
        }
      }
    }
  }
}
