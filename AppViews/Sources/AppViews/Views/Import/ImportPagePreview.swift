//
//  ImportPagePreview.swift
//  AppViews
//

import AppShared
import ImageIO
import PDFKit
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// The files of an import as pages to swipe through, like the document
/// detail's preview: a PDF's pages, one page per image, or QuickLook's
/// thumbnail for anything else. A tap opens the full preview.
public struct ImportPagePreview: View {
  /// A file and the name to show for it.
  public struct File: Equatable, Sendable {
    public let url: URL
    public let name: String

    public init(url: URL, name: String) {
      self.url = url
      self.name = name
    }
  }

  private enum Content {
    case loading
    case pages(PDFDocument)
    case thumbnail(UIImage?)
  }

  let files: [File]

  @State private var content = Content.loading
  @State private var page = 0
  @State private var fullPreview: FullPreview?
  @Environment(\.displayScale) private var displayScale

  private struct FullPreview: Identifiable {
    let id = UUID()
    let index: Int
  }

  public init(files: [File]) {
    self.files = files
  }

  /// Images become pages of one preview document, so several of them page
  /// the same way a PDF does.
  private static func load(_ files: [File]) async -> Content {
    let urls = files.map(\.url)
    let types = urls.map { UTType(filenameExtension: $0.pathExtension) }
    if urls.count == 1, types[0]?.conforms(to: .pdf) == true {
      if let document = await PDFDocument.loadBackground(url: urls[0]) {
        return .pages(document)
      }
    } else if !urls.isEmpty, types.allSatisfy({ $0?.conforms(to: .image) == true }) {
      let images = await Task.detached { urls.compactMap(downsampled) }.value
      let document = PDFDocument()
      for image in images {
        if let page = PDFPage(image: image) {
          document.insert(page, at: document.pageCount)
        }
      }
      if document.pageCount > 0 { return .pages(document) }
    }
    guard let url = urls.first else { return .thumbnail(nil) }
    let request = QLThumbnailGenerator.Request(
      fileAt: url, size: CGSize(width: 480, height: 640), scale: 2,
      representationTypes: .thumbnail)
    let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(
      for: request)
    return .thumbnail(thumbnail?.uiImage)
  }

  /// A screen-sized, upright copy: the preview does not need the camera's
  /// full resolution in memory.
  private nonisolated static func downsampled(_ url: URL) -> UIImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 1600,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map {
      UIImage(cgImage: $0)
    }
  }

  private func open() {
    // A PDF is one file, whatever page is showing.
    fullPreview = FullPreview(index: files.count > 1 ? min(page, files.count - 1) : 0)
  }

  @ViewBuilder
  private var pages: some View {
    switch content {
    case .loading:
      Color.clear
        .frame(height: 240)
        .overlay { ProgressView() }
    case .pages(let document):
      PDFPagingPreview(document: document, currentPage: $page, onTap: open)
    case .thumbnail(let image):
      Button(action: open) {
        Group {
          if let image {
            Image(uiImage: image)
              .resizable()
              .scaledToFit()
              .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
              .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                  .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1 / displayScale))
          } else {
            Image(systemName: "doc")
              .font(.system(size: 64))
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, minHeight: 200)
          }
        }
        .padding(.horizontal, PDFPagingPreview.pageInset)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(.imports(.previewOpen)))
    }
  }

  private var indicator: Text? {
    switch content {
    case .pages(let document):
      Text(.app(.pageIndicator(page + 1, document.pageCount)))
    case .thumbnail:
      files.first.map { Text(verbatim: $0.url.pathExtension.uppercased()) }
    case .loading:
      nil
    }
  }

  public var body: some View {
    pages
      // On a wide sheet a page as wide as the sheet would fill the screen.
      .frame(maxWidth: 430)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 16)
      .background(Color(.systemGray6))
      .clipped()
      .overlay(alignment: .bottom) {
        if let indicator {
          indicator
            .font(.caption2)
            .fontWeight(.semibold)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .backport.glassEffect(.regular, in: Capsule(), orFill: .ultraThinMaterial)
            .contentTransition(.numericText())
            .animation(.default, value: page)
            .padding(.bottom, 24)
            .allowsHitTesting(false)
        }
      }
      .task(id: files) {
        page = 0
        content = await Self.load(files)
      }
      .fullScreenCover(item: $fullPreview) { preview in
        ImportQuickLook(files: files, initialIndex: preview.index)
      }
  }
}

/// The full-screen QuickLook preview of files being imported, with a way
/// back to what presented it.
public struct ImportQuickLook: View {
  let files: [ImportPagePreview.File]
  let initialIndex: Int

  @Environment(\.dismiss) private var dismiss

  public init(files: [ImportPagePreview.File], initialIndex: Int = 0) {
    self.files = files
    self.initialIndex = initialIndex
  }

  public var body: some View {
    NavigationStack {
      QuickLookView(
        items: files.map { QuickLookView.Item(url: $0.url, title: $0.name) },
        initialIndex: initialIndex
      )
      .ignoresSafeArea(.container, edges: .bottom)
      .navigationTitle(files.indices.contains(initialIndex) ? files[initialIndex].name : "")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(String(localized: .app(.done))) {
            dismiss()
          }
        }
      }
    }
  }
}

extension ImportDraftEditor {
  /// The draft's files for the preview, under their original names.
  public var previewFiles: [ImportPagePreview.File] {
    zip(fileURLs, pending.files).map {
      ImportPagePreview.File(url: $0, name: $1.originalFilename)
    }
  }
}
