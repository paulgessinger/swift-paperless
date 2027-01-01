//
//  ImportPagePreview.swift
//  AppViews
//

import AppShared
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
    case pages([ImportPreviewPage])
    case thumbnail(UIImage?)
    case tooLarge
  }

  let files: [File]

  @State private var content = Content.loading
  @State private var page = 0
  @State private var showPreview = false
  @Namespace private var namespace
  @Environment(\.displayScale) private var displayScale

  public init(files: [File]) {
    self.files = files
  }

  private static func load(_ files: [File]) async -> Content {
    let urls = files.map(\.url)
    guard ImportMemory.allows(.preview, on: urls) else { return .tooLarge }
    let types = urls.map { UTType(filenameExtension: $0.pathExtension) }
    var pages: [ImportPreviewPage] = []
    if urls.count == 1, types[0]?.conforms(to: .pdf) == true {
      pages = await ImportPreviewPage.pages(ofPDF: urls[0])
    } else if types.allSatisfy({ $0?.conforms(to: .image) == true }) {
      pages = urls.compactMap(ImportPreviewPage.init(image:))
      // The full preview opens the file at the page's index.
      if pages.count < urls.count { pages = [] }
    }
    if let first = pages.first {
      // Ready when the page shows.
      _ = await ImportPageImages.shared.image(of: first)
      return .pages(pages)
    }
    guard let url = urls.first else { return .thumbnail(nil) }
    let request = QLThumbnailGenerator.Request(
      fileAt: url, size: CGSize(width: 480, height: 640), scale: 2,
      representationTypes: .thumbnail)
    let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(
      for: request)
    return .thumbnail(thumbnail?.uiImage)
  }

  private func open() {
    showPreview = true
  }

  private func framed(_ page: some View) -> some View {
    page
      .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 20, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1 / displayScale))
  }

  @ViewBuilder
  private var pages: some View {
    switch content {
    case .loading:
      Color.clear
        .frame(height: 240)
        .overlay { ProgressView() }
    case .pages(let pages):
      PagingPreview(
        pageCount: pages.count, currentPage: $page, transitionID: TransitionID.doc,
        transitionNamespace: namespace, onTap: open, aspectRatio: { pages[$0].aspectRatio }
      ) { index in
        framed(ImportPreviewPageView(page: pages[index]))
      }
    case .thumbnail(let image):
      Button(action: open) {
        Group {
          if let image {
            framed(
              Image(uiImage: image)
                .resizable()
                .scaledToFit())
          } else {
            Image(systemName: "doc")
              .font(.system(size: 64))
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, minHeight: 200)
          }
        }
        .backport.matchedTransitionSource(id: TransitionID.doc, in: namespace)
        .padding(.horizontal, PDFPagingPreview.pageInset)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(.imports(.previewOpen)))
    case .tooLarge:
      ImportTooLargeNotice()
    }
  }

  private var indicator: Text? {
    switch content {
    case .pages(let pages):
      Text(.app(.pageIndicator(page + 1, pages.count)))
    case .thumbnail:
      files.first.map { Text(verbatim: $0.url.pathExtension.uppercased()) }
    case .loading, .tooLarge:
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
        let loaded = await Self.load(files)
        guard !Task.isCancelled else { return }
        content = loaded
        if files.count == 1 { await ImportPreviewDocuments.prefetch(files[0].url) }
      }
      .importFilePreview(
        isPresented: $showPreview, files: files, page: $page, sourceID: TransitionID.doc,
        in: namespace)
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
