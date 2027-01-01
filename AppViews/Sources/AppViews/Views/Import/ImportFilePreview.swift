//
//  ImportFilePreview.swift
//  AppViews
//

import AppShared
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// PDFs of imports, opened ahead of the full preview, so it shows the pages
/// from the first frame. An import's file does not change while it is a draft.
@MainActor
enum ImportPreviewDocuments {
  private static let cache: NSCache<NSURL, PDFDocument> = {
    let cache = NSCache<NSURL, PDFDocument>()
    cache.countLimit = 8
    return cache
  }()

  /// Whether the full preview shows PDFs with PDFKit. In an extension it takes
  /// QuickLook, which works in a process of its own: PDFKit can need more
  /// memory than an extension has.
  static let usesPDFKit = Bundle.main.bundleURL.pathExtension != "appex"

  static func cached(_ url: URL) -> PDFDocument? {
    cache.object(forKey: url as NSURL)
  }

  /// Opens `url` ahead of a preview, if it is a PDF.
  static func prefetch(_ url: URL?) async {
    guard usesPDFKit, let url,
      UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true
    else { return }
    _ = await load(url)
  }

  static func load(_ url: URL) async -> PDFDocument? {
    if let document = cached(url) { return document }
    guard let document = await PDFDocument.loadBackground(url: url) else { return nil }
    cache.setObject(document, forKey: url as NSURL)
    return document
  }
}

/// The large preview of files being imported, as the document screen shows a
/// document: the searchable PDF view for a PDF, and QuickLook for the rest.
/// See ``ImportPreviewDocuments/usesPDFKit`` for the exception.
private struct ImportFilePreview: View {
  let files: [ImportPagePreview.File]
  @Binding var page: Int

  private enum Content {
    case loading
    case pdf(PDFDocument)
    case files
    case tooLarge
  }

  @State private var content: Content
  @Environment(\.dismiss) private var dismiss

  init(files: [ImportPagePreview.File], page: Binding<Int>) {
    self.files = files
    _page = page
    let document = Self.pdfURL(of: files).flatMap(ImportPreviewDocuments.cached)
    _content = State(initialValue: document.map(Content.pdf) ?? .loading)
  }

  private static func pdfURL(of files: [ImportPagePreview.File]) -> URL? {
    guard ImportPreviewDocuments.usesPDFKit, files.count == 1, let url = files.first?.url,
      UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true
    else { return nil }
    return url
  }

  /// Photos are pages, so the one on screen opens first.
  private var initialIndex: Int { min(max(page, 0), max(files.count - 1, 0)) }

  private var dismissButton: some ToolbarContent {
    ToolbarItem(placement: .topBarLeading) {
      CancelIconButton { dismiss() }
    }
  }

  var body: some View {
    NavigationStack {
      Group {
        switch content {
        case .loading:
          ProgressView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { dismissButton }
        case .pdf(let document):
          SearchablePDFPreview(document: document, currentPage: $page)
            .ignoresSafeArea(.container)
        case .files:
          QuickLookView(
            items: files.map { QuickLookView.Item(url: $0.url, title: $0.name) },
            initialIndex: initialIndex
          )
          .ignoresSafeArea(.container, edges: .bottom)
          .toolbar { dismissButton }
        case .tooLarge:
          ImportTooLargeNotice()
            .toolbar { dismissButton }
        }
      }
      .navigationBarTitleDisplayMode(.inline)
      // Swiping between several files would leave the first one's name behind.
      .navigationTitle(files.count == 1 ? files[0].name : "")
    }
    .task {
      guard case .loading = content else { return }
      if !ImportMemory.allows(.preview, on: files.map(\.url)) {
        content = .tooLarge
      } else if let url = Self.pdfURL(of: files),
        let document = await ImportPreviewDocuments.load(url)
      {
        content = .pdf(document)
      } else {
        content = .files
      }
    }
  }
}

extension View {
  /// Presents the preview of `files`, zooming out of the element registered
  /// as `sourceID` in `namespace`: in a sheet, and full screen on an iPad,
  /// where a sheet is a small form.
  func importFilePreview(
    isPresented: Binding<Bool>, files: [ImportPagePreview.File], page: Binding<Int>,
    sourceID: some Hashable, in namespace: Namespace.ID
  ) -> some View {
    // The size class does not tell: inside a form sheet it is compact.
    let fullScreen = UIDevice.current.userInterfaceIdiom == .pad
    func presented(_ matches: Bool) -> Binding<Bool> {
      Binding(
        get: { matches && isPresented.wrappedValue },
        set: { if matches { isPresented.wrappedValue = $0 } })
    }
    func preview() -> some View {
      ImportFilePreview(files: files, page: page)
        .backport.navigationTransitionZoom(sourceID: sourceID, in: namespace)
    }
    return
      sheet(isPresented: presented(!fullScreen)) { preview() }
      .fullScreenCover(isPresented: presented(fullScreen)) { preview() }
  }
}
