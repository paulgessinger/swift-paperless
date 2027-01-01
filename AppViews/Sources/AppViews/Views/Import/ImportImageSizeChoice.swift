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
/// made when they are chosen, so their size is the real one. Neither is
/// selected while the drafts differ.
struct ImportImageSizeChoice: View {
  let drafts: [PendingImport]
  let files: ImportFileStore
  /// The choice until it is written. The drafts are not to be uploaded, moved
  /// or replaced before.
  @Binding var pending: Bool?
  /// Writes the choice to the drafts.
  let setReduced: (Bool) async throws -> Void

  @Environment(\.keepImportsForApp) private var keepForApp
  @EnvironmentObject private var errorController: ErrorController
  @State private var showTooLarge = false
  @State private var showCombineTooLarge = false

  private var images: [PendingImport] { drafts.filter(\.hasImages) }

  /// `nil` if the drafts differ.
  private var isReduced: Bool? {
    let choices = Set(images.map(\.isReduced))
    return choices.count == 1 ? choices.first : nil
  }

  private func choose(_ reduced: Bool) {
    guard pending == nil, reduced != isReduced else { return }
    func sources(_ drafts: [PendingImport]) -> [URL] {
      drafts.flatMap(\.files).filter(\.isImage).map(files.url(for:))
    }
    if reduced {
      guard ImportMemory.allows(.reducing, on: sources(images)) else {
        showTooLarge = true
        return
      }
    } else if keepForApp != nil {
      // The PDF is made of the originals then.
      guard ImportMemory.allows(.combining, on: sources(images.filter(\.isCombined))) else {
        showCombineTooLarge = true
        return
      }
    }
    pending = reduced
    Task {
      defer { pending = nil }
      do {
        if reduced { try await files.reduceImages(of: images) }
        try await setReduced(reduced)
      } catch {
        Logger.shared.error("Changing the image size failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  private var footer: String {
    let originalBytes = images.reduce(0) { $0 + $1.byteSize }
    let bytes = images.reduce(0) { $0 + files.uploadSize(of: $1) }
    let (original, upload) = (ImportStatusText.size(originalBytes), ImportStatusText.size(bytes))
    let resource: LocalizedStringResource
    if isReduced == nil {
      resource = .imports(.imageSizeMixedFooter(upload, original))
    } else if bytes < originalBytes {
      resource = .imports(.imageSizeSmallerFooter(upload, original))
    } else if images.contains(where: \.convertsImages) {
      resource = .imports(.imageSizeConvertedFooter(original))
    } else if isReduced == true {
      resource = .imports(.imageSizeSmallerNoGain(original))
    } else {
      resource = .imports(.imageSizeOriginalFooter(original))
    }
    var text = String(localized: resource)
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
          selection: Binding(
            get: { pending ?? isReduced },
            set: { if let choice = $0 { choose(choice) } })
        ) {
          Text(.imports(.imageSizeOriginal)).tag(Optional(false))
          Text(.imports(.imageSizeSmaller)).tag(Optional(true))
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(pending != nil)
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
      .alert(
        Text(String(localized: .imports(.combineTooLargeTitle))), isPresented: $showCombineTooLarge
      ) {
        if let keepForApp {
          Button(String(localized: .imports(.keepForLater)), action: keepForApp)
        }
        Button(String(localized: .app(.ok)), role: .cancel) {}
      } message: {
        Text(.imports(.imageSizeCombineTooLargeMessage))
      }
    }
  }
}
