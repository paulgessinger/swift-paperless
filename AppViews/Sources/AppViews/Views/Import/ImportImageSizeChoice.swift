//
//  ImportImageSizeChoice.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI
import os

/// Whether the images of drafts are uploaded as they are or as smaller copies,
/// with what that does to them. Nothing without images. The smaller copies are
/// made when they are chosen, so their size is the real one.
struct ImportImageSizeChoice: View {
  let drafts: [PendingImport]
  let files: ImportFileStore
  /// Writes the choice to the drafts.
  let setReduced: (Bool) async throws -> Void

  @Environment(\.keepImportsForApp) private var keepForApp
  @EnvironmentObject private var errorController: ErrorController
  /// The choice until it is written.
  @State private var pending: Bool?
  @State private var showTooLarge = false

  private var images: [PendingImport] { drafts.filter(\.hasImages) }
  private var isReduced: Bool { images.allSatisfy(\.isReduced) }

  private func choose(_ reduced: Bool) {
    guard pending == nil, reduced != isReduced else { return }
    let sources = drafts.flatMap(\.files).filter(\.isImage).map(files.url(for:))
    guard !reduced || ImportMemory.allows(.reducing, on: sources) else {
      showTooLarge = true
      return
    }
    pending = reduced
    Task {
      defer { pending = nil }
      do {
        if reduced { try await files.reduceImages(of: images) }
        try await setReduced(reduced)
        ImportDefaults.shared.reducesImages = reduced
      } catch {
        Logger.shared.error("Changing the image size failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  private var footer: String {
    let original = images.reduce(0) { $0 + $1.byteSize }
    var text: String
    if isReduced {
      let reduced = images.reduce(0) { $0 + files.uploadSize(of: $1) }
      text = String(
        localized: reduced < original
          ? .imports(
            .imageSizeSmallerFooter(
              ImportStatusText.size(reduced), ImportStatusText.size(original)))
          : .imports(.imageSizeSmallerNoGain(ImportStatusText.size(original))))
    } else {
      text = String(localized: .imports(.imageSizeOriginalFooter(ImportStatusText.size(original))))
    }
    if images.count < drafts.count {
      text += " " + String(localized: .imports(.imageSizeOtherFiles))
    }
    return text
  }

  var body: some View {
    if !images.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        Text(.imports(.imageSizeLabel))
          .font(.subheadline)
          .accessibilityHidden(true)
        Picker(
          String(localized: .imports(.imageSizeLabel)),
          selection: Binding(get: { pending ?? isReduced }, set: choose)
        ) {
          Text(.imports(.imageSizeOriginal)).tag(false)
          Text(.imports(.imageSizeSmaller)).tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        Group {
          if pending == true {
            HStack(spacing: 6) {
              ProgressView().controlSize(.small)
              Text(.imports(.imageSizePreparing))
            }
          } else {
            Text(footer)
          }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
      }
      .alert(
        Text(String(localized: .imports(.imageSizeTooLargeTitle))), isPresented: $showTooLarge
      ) {
        if let keepForApp {
          Button(String(localized: .imports(.keepForLater)), action: keepForApp)
        }
        Button(String(localized: .app(.ok)), role: .cancel) {}
      } message: {
        Text(.imports(.imageSizeTooLargeMessage))
      }
    }
  }
}
