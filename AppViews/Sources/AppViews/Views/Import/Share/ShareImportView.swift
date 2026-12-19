//
//  ShareImportView.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI
import UniformTypeIdentifiers

/// The server a share uploads to.
struct ShareServerPill: View {
  let label: String

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "server.rack")
        .foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 1) {
        Text(.imports(.shareUploadsTo))
          .font(.caption2)
          .fontWeight(.semibold)
          .textCase(.uppercase)
          .foregroundStyle(.secondary)
        Text(label)
          .font(.subheadline)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    .accessibilityElement(children: .combine)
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

/// Several shared items and the ways to go on with them.
struct ShareOverviewView: View {
  let model: ShareImportModel

  private func kind(_ draft: PendingImport) -> String? {
    draft.files.first.flatMap { UTType($0.type)?.localizedDescription }
  }

  private func thumbnailURL(_ draft: PendingImport) -> URL? {
    draft.files.first.map { model.queue.store.files.url(for: $0) }
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          ShareServerPill(label: model.serverLabel)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }

        Section {
          ForEach(model.drafts) { draft in
            HStack(spacing: 12) {
              ImportThumbnail(url: thumbnailURL(draft), size: CGSize(width: 40, height: 52))
              VStack(alignment: .leading, spacing: 2) {
                Text(draft.files.first?.originalFilename ?? draft.displayTitle)
                  .fontWeight(.semibold)
                  .lineLimit(1)
                  .truncationMode(.middle)
                Text(ImportStatusText.joined([kind(draft), ImportStatusText.extent(of: draft)]))
                  .font(.footnote)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
              }
              Spacer(minLength: 0)
              Text(.imports(.shareItemReady))
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.fill.tertiary, in: Capsule())
            }
            .accessibilityElement(children: .combine)
          }
        } header: {
          Text(.imports(.shareOverviewHeader))
        }

        Section {
          VStack(spacing: 10) {
            Button(action: model.uploadAll) {
              Text(.imports(.shareUploadAll))
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button(action: model.editIndividually) {
              Text(.imports(.shareEditIndividually))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button(action: model.finishInApp) {
              Text(.imports(.shareFinishInApp))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderless)
            .padding(.top, 4)
          }
          .controlSize(.large)
          .listRowBackground(Color.clear)
          .listRowInsets(EdgeInsets())
        } footer: {
          Text(.imports(.shareOverviewFooter))
        }
      }
      .navigationTitle(Text(String(localized: .imports(.bulkTitle(model.drafts.count)))))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(String(localized: .app(.cancel)), role: .cancel, action: model.cancel)
        }
      }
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
    switch model.phase {
    case .overview:
      ShareOverviewView(model: model)
    case .editing(.single(let session)):
      AddDocumentSheet(
        session: session, onSaved: { model.didSave([$0.id]) }, onClose: model.editingFinished
      ) {
        ShareServerPill(label: model.serverLabel)
      }
    case .editing(.bulk(let editor)):
      ImportBulkEditSheet(
        editor: editor, onSaved: { model.didSave($0.map(\.id)) }, onClose: model.editingFinished
      ) {
        ShareServerPill(label: model.serverLabel)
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
