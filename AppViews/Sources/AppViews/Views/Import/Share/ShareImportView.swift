//
//  ShareImportView.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI
import os

/// The server a share uploads to, and a menu to pick another one where there
/// are several.
struct ShareServerPill: View {
  let model: ShareImportModel

  @Environment(ConnectionManager.self) private var connectionManager
  @EnvironmentObject private var errorController: ErrorController

  /// The switch is taking long enough to say so. It is mostly done before the
  /// menu has closed.
  @State private var showsProgress = false

  private var hasChoice: Bool { connectionManager.connections.count > 1 }

  private func select(_ connection: StoredConnection) {
    Task {
      do {
        try await model.switchServer(to: connection)
      } catch {
        Logger.shared.error("Moving a share to another server failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  private var pill: some View {
    HStack(spacing: 10) {
      Image(systemName: "server.rack")
        .foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 1) {
        Text(.imports(.shareUploadsTo))
          .font(.caption2)
          .fontWeight(.semibold)
          .textCase(.uppercase)
          .foregroundStyle(.secondary)
        let title = connectionManager.title(of: model.server)
        Text(title.name ?? title.address)
          .font(.subheadline)
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer(minLength: 0)
      if hasChoice {
        Image(systemName: "chevron.up.chevron.down")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
          .opacity(showsProgress ? 0 : 1)
          .overlay {
            if showsProgress { ProgressView() }
          }
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(
      Color(uiColor: .quaternarySystemFill),
      in: RoundedRectangle(cornerRadius: 14, style: .continuous)
    )
    .contentShape(.rect)
    .accessibilityElement(children: .combine)
  }

  var body: some View {
    if hasChoice {
      Menu {
        ConnectionSelectionViews(
          connectionManager: connectionManager, selected: model.server.id, onSelect: select)
      } label: {
        pill
      }
      .buttonStyle(.plain)
      .disabled(model.isPreparingImages)
      .task(id: model.isSwitchingServer) {
        if model.isSwitchingServer {
          try? await Task.sleep(for: .seconds(0.5))
          guard !Task.isCancelled else { return }
        }
        showsProgress = model.isSwitchingServer
      }
      .accessibilityHint(Text(.settings(.chooseServerAccessibilityLabel)))
    } else {
      pill
    }
  }
}

/// How the upload of a share's only item stands.
struct ShareUploadStatusCard: View {
  let item: ImportActivityItem?
  let isUploading: Bool

  private var isUploaded: Bool { item.map(ImportShareSummary.isUploaded) ?? false }

  private var bytes: String? {
    guard let progress = item?.progress else { return nil }
    return String(
      localized: .imports(
        .statusUploadingProgress(
          ImportStatusText.size(progress.sentBytes), ImportStatusText.size(progress.totalBytes))))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if isUploaded {
        Label {
          Text(.imports(.shareUploadedTitle))
            .fontWeight(.semibold)
        } icon: {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
        }
        Text(.imports(.shareUploadedDetail))
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else if isUploading {
        HStack {
          Text(.imports(.statusUploading))
            .fontWeight(.semibold)
          Spacer()
          if let bytes {
            Text(bytes)
              .font(.footnote)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
        }
        if let fraction = item?.uploadFraction {
          ProgressView(value: fraction)
        } else {
          ProgressView()
            .progressViewStyle(.linear)
        }
        Text(.imports(.shareLockedHint))
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ShareSavedForAppNote(count: 1, reason: item.map { ImportStatusText.subtitle(of: $0) })
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    .animation(.default, value: isUploaded)
    .animation(.default, value: isUploading)
  }
}

/// Says that what did not upload is kept and the app sends it.
struct ShareSavedForAppNote: View {
  let count: Int
  var reason: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label {
        Text(.imports(.shareSavedForAppTitle))
          .fontWeight(.semibold)
      } icon: {
        Image(systemName: "tray.and.arrow.down.fill")
          .foregroundStyle(.orange)
      }
      if let reason {
        Text(reason)
          .font(.footnote)
      }
      Text(.imports(.shareSavedForAppMessage(count)))
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
  }
}

/// A share of one item after Save: its form, read-only, with the upload on
/// top.
struct ShareSingleStatusView: View {
  let model: ShareImportModel
  let editor: ImportDraftEditor

  var body: some View {
    NavigationStack {
      ImportDraftForm(editor: editor) {
        ShareUploadStatusCard(
          item: model.summary.items.first, isUploading: model.isUploading)
      }
      // The draft is no longer one: the form only shows what was sent.
      .allowsHitTesting(false)
      .navigationTitle(Text(.app(.documentAdd)))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          if !model.isUploading {
            Button(String(localized: .app(.done)), action: model.done)
              .fontWeight(.semibold)
          }
        }
      }
    }
  }
}

/// What a share of several items saved, uploading or done.
struct ShareSummaryView: View {
  let model: ShareImportModel

  private var summary: ImportShareSummary { model.summary }

  private var title: LocalizedStringResource {
    summary.isComplete
      ? .imports(.shareUploadedTitle) : .imports(.shareUploadingTitle(summary.items.count))
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          VStack(alignment: .leading, spacing: 8) {
            let bytes = summary.bytes
            HStack {
              Text(.imports(.shareUploadedCount(summary.uploaded, summary.items.count)))
                .fontWeight(.semibold)
              Spacer()
              Text(
                .imports(
                  .statusUploadingProgress(
                    ImportStatusText.size(bytes.sent), ImportStatusText.size(bytes.total)))
              )
              .font(.footnote)
              .monospacedDigit()
              .foregroundStyle(.secondary)
            }
            ProgressView(
              value: bytes.total > 0 ? Double(bytes.sent) / Double(bytes.total) : 0)
          }
        }

        Section {
          ForEach(summary.items) { item in
            ImportActivityRow(item: item) { EmptyView() }
          }
        } footer: {
          if model.isUploading {
            Text(.imports(.shareRunningFooter))
          }
        }

        if !model.isUploading, summary.unfinished > 0 {
          Section {
            ShareSavedForAppNote(count: summary.unfinished)
          }
        }
      }
      .animation(.default, value: summary)
      .animation(.default, value: model.isUploading)
      .navigationTitle(Text(String(localized: title)))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(String(localized: .app(.done)), action: model.done)
            .fontWeight(.semibold)
            .disabled(model.isUploading)
        }
      }
    }
  }
}

/// The Share Extension's screens for one share.
public struct ShareImportView: View {
  let model: ShareImportModel

  public init(model: ShareImportModel) {
    self.model = model
  }

  public var body: some View {
    content
      // An edit or upload now would be for the old server.
      .allowsHitTesting(!model.isSwitchingServer)
      .animation(.default, value: model.server.id)
  }

  @ViewBuilder
  private var content: some View {
    switch model.phase {
    case .editing(.single(let session)):
      AddDocumentSheet(
        session: session, onSaved: { model.didSave([$0.id]) }, onClose: model.editingFinished
      ) {
        ShareServerPill(model: model)
      }
    case .editing(.bulk(let editor)):
      ImportBulkEditSheet(
        editor: editor, onSaved: { model.didSave($0.map(\.id)) }, onClose: model.editingFinished
      ) {
        ShareServerPill(model: model)
      }
    case .status:
      if let editor = model.singleEditor, model.saved.count == 1 {
        ShareSingleStatusView(model: model, editor: editor)
      } else {
        ShareSummaryView(model: model)
      }
    }
  }
}
