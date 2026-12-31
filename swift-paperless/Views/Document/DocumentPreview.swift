//
//  DocumentPreview.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 11.09.25.
//

import AppShared
import AppViews
import DataModel
import Nuke
import NukeUI
import PDFKit
import SwiftUI
import os

private enum DownloadState: Equatable {
  case initial
  case loading
  case loaded(PDFDocument)
  /// Downloaded, but not something PDFKit opens; the thumbnail stands in.
  case notPDF
  case error

  static func == (lhs: DownloadState, rhs: DownloadState) -> Bool {
    switch (lhs, rhs) {
    case (.initial, .initial), (.loading, .loading), (.loaded, .loaded), (.notPDF, .notPDF),
      (.error, .error):
      true
    default:
      false
    }
  }
}

struct DocumentPreview: View {
  var document: Document
  var downloadState: DocumentDownloadState
  var isRefreshing = false
  @Binding var currentPage: Int

  var transitionID: AnyHashable? = nil
  var transitionNamespace: Namespace.ID? = nil
  var zoomSource: PageZoomSource? = nil
  var onTap: (() -> Void)? = nil

  var body: some View {
    IntegratedDocumentPreview(
      document: document,
      downloadState: downloadState,
      isRefreshing: isRefreshing,
      currentPage: $currentPage,
      transitionID: transitionID,
      transitionNamespace: transitionNamespace,
      zoomSource: zoomSource,
      onTap: onTap
    )
  }
}

@MainActor
@Observable
private final class IntegratedDocumentPreviewModel {
  var download: DownloadState = .initial
  var downloadProgress: Double = 0.0
  var hasReceivedProgress = false

  func loadDocument(
    store: DocumentStore,
    document: Document,
    pipeline: ImagePipeline,
    image: FetchImage
  ) async {

    // @TODO: If we have a cache hit on the downloaded PDF, skip the blurred thumbnail

    image.transaction = Transaction(animation: .linear(duration: 0.1))

    image.pipeline = pipeline

    do {
      try image.load(store.thumbnailImageRequest(for: document))
    } catch {
      Logger.shared.error("Error loading document thumbnail: \(error)")
    }

    switch download {
    case .initial:
      download = .loading
      hasReceivedProgress = false
      downloadProgress = 0
      do {
        let url = try await store.repository.download(
          document: document,
          original: false,
          progress: { @Sendable value in
            Task { @MainActor in
              self.hasReceivedProgress = true
              self.downloadProgress = value
            }
          })

        guard let pdfDocument = await PDFDocument.loadBackground(url: url) else {
          download = .notPDF
          return
        }
        download = .loaded(pdfDocument)
      } catch {
        download = .error
        Logger.shared.error("Unable to get document downloaded for preview rendering: \(error)")
      }

    default:
      break
    }
  }
}

private struct PDFPageView: View {
  let document: PDFDocument
  let pageIndex: Int
  let aspectRatio: CGFloat
  var zoomSource: PageZoomSource? = nil

  @Environment(\.displayScale) private var displayScale

  var body: some View {
    PDFKitView(
      document: document,
      displayMode: .singlePage,
      pageShadows: false,
      autoScales: true,
      userInteraction: false,
      displayPageBreaks: false,
      pageBreakMargins: .zero,
      pageIndex: pageIndex,
      onMake: { view in
        // On the view rather than with SwiftUI modifiers: the zoom transition
        // moves and hides only this view, so the rest would stay behind.
        view.backgroundColor = .white
        view.layer.cornerRadius = 20
        view.layer.cornerCurve = .continuous
        view.layer.borderColor = UIColor.black.withAlphaComponent(0.15).cgColor
        view.layer.borderWidth = 1 / displayScale
        view.clipsToBounds = true
        zoomSource?.register(view, page: pageIndex)
      }
    )
    .aspectRatio(aspectRatio, contentMode: .fit)
    // The PDF view takes no touches, so a button around it needs a shape to hit.
    .contentShape(Rectangle())
  }
}

// Per-cell sentinel id used by inactive PDF pages so that the
// `matchedTransitionSource` modifier can be applied unconditionally without
// every page colliding on the real transition id. The destination only ever
// looks for the caller's real id, so these sentinels never match anything.
private struct InactivePageSourceID: Hashable {
  let index: Int
}

private struct PDFPagingPreview: View {
  let document: PDFDocument
  @Binding var currentPage: Int

  var transitionID: AnyHashable? = nil
  var transitionNamespace: Namespace.ID? = nil
  var zoomSource: PageZoomSource? = nil
  var onTap: (() -> Void)? = nil

  @State private var scrolledPage: Int? = 0

  static let pageInset: CGFloat = 80
  private static let pageSpacing: CGFloat = 16

  private var pageCount: Int {
    document.pageCount
  }

  private func aspectRatio(for pageIndex: Int) -> CGFloat {
    guard let page = document.page(at: pageIndex) else { return 1.0 }
    let size = page.bounds(for: .trimBox).size
    return size.width / size.height
  }

  private var firstPageAspectRatio: CGFloat {
    aspectRatio(for: 0)
  }

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      LazyHStack(spacing: Self.pageSpacing) {
        ForEach(0..<pageCount, id: \.self) { index in
          let isActive = index == (scrolledPage ?? 0)
          Button {
            onTap?()
          } label: {
            PDFPageView(
              document: document,
              pageIndex: index,
              aspectRatio: aspectRatio(for: index),
              zoomSource: zoomSource
            )
            .containerRelativeFrame(.horizontal)
            .aspectRatio(aspectRatio(for: index), contentMode: .fit)
          }
          .buttonStyle(.plain)
          .allowsHitTesting(isActive && onTap != nil)
          // The matchedTransitionSource modifier is *always* applied — only
          // the `id` value differs between active and inactive pages. The
          // outer `if let` is stable across a swipe (transitionID/namespace
          // are fixed by the parent), so SwiftUI sees the same modifier
          // chain on every render and the PDFKit view's identity does not
          // churn when `isActive` flips. Inactive pages register under a
          // per-cell sentinel id that the destination never looks for, so
          // matching behaves as if only the active page were registered.
          .apply { view in
            if let transitionID, let transitionNamespace {
              view.backport.matchedTransitionSource(
                id: isActive
                  ? transitionID
                  : AnyHashable(InactivePageSourceID(index: index)),
                in: transitionNamespace
              )
            } else {
              view
            }
          }
        }
      }
      .scrollTargetLayout()
      .fixedSize(horizontal: false, vertical: true)
    }
    .contentMargins(.horizontal, Self.pageInset, for: .scrollContent)
    .scrollTargetBehavior(.viewAligned)
    .scrollPosition(id: $scrolledPage, anchor: .center)
    .scrollClipDisabled()
    .onChange(of: scrolledPage) { _, newValue in
      if let newValue {
        currentPage = newValue
      }
    }
    .onChange(of: currentPage) { _, newValue in
      if scrolledPage != newValue {
        scrolledPage = newValue
      }
    }
  }
}

private struct IntegratedDocumentPreview: View {
  @Environment(DocumentStore.self) private var store
  @Environment(\.displayScale) private var displayScale
  @State private var showLoadingOverlay = false
  @State private var thumbnailHidden = false
  var document: Document
  var downloadState: DocumentDownloadState
  /// Shown as a small spinner next to the page count, for a check that runs
  /// while the PDF stays usable.
  var isRefreshing = false
  @Binding var currentPage: Int

  var transitionID: AnyHashable? = nil
  var transitionNamespace: Namespace.ID? = nil
  var zoomSource: PageZoomSource? = nil
  var onTap: (() -> Void)? = nil

  @StateObject private var image = FetchImage()

  private static let loadingOverlayDelay: Duration = .seconds(0.5)
  private static let pdfFadeInDuration: TimeInterval = 0.35

  /// The server's thumbnail, blurred while it stands in for a PDF still to
  /// load. Without one, a file that isn't a PDF gets a generic symbol so
  /// there is something to tap.
  @ViewBuilder
  private func thumbnail(blurred: Bool) -> some View {
    if let thumbnail = image.image {
      thumbnail
        .resizable()
        .scaledToFit()
        .blur(radius: blurred ? 5 : 0, opaque: true)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 20, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1 / displayScale)
        )
        .padding(.horizontal, PDFPagingPreview.pageInset)
    } else if !blurred {
      Image(systemName: "doc")
        .font(.system(size: 64))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 200)
    }
  }

  var body: some View {
    ZStack {
      // Thumbnail acts as a stable underlay while the PDF fades in on top.
      // Avoids both layers being ~50% transparent mid-animation, which would
      // bleed the dark background through and look like "fading through black".
      // Once the PDF is fully opaque, `thumbnailHidden` flips and the
      // thumbnail unmounts — without animation, since the flip happens
      // outside the .animation(value: downloadState) scope — so the now-
      // invisible thumbnail no longer peeks through during page scrolling.
      //
      // It also stays put under an `.error`: offline (or any failed PDF
      // download) we keep the cached thumbnail rather than swapping in a
      // placeholder symbol.
      if case .loaded(url: _, content: .file) = downloadState {
        // QuickLook has no page view to scroll, so the sharp thumbnail is the
        // preview, and tapping it opens the file.
        Button {
          onTap?()
        } label: {
          thumbnail(blurred: false)
        }
        .buttonStyle(.plain)
        .disabled(onTap == nil)
        .apply { view in
          if let transitionID, let transitionNamespace {
            view.backport.matchedTransitionSource(id: transitionID, in: transitionNamespace)
          } else {
            view
          }
        }
      } else if !thumbnailHidden {
        thumbnail(blurred: true)
          .transition(.identity)
      }

      if case .loaded(url: _, content: .pdf(let pdfDocument)) = downloadState {
        PDFPagingPreview(
          document: pdfDocument,
          currentPage: $currentPage,
          transitionID: transitionID,
          transitionNamespace: transitionNamespace,
          zoomSource: zoomSource,
          onTap: onTap
        )
        .transition(.opacity)
        .scrollDisabled(!thumbnailHidden)
      }

      // The "unable to load" placeholder shows only when the PDF failed *and*
      // there's no thumbnail to fall back on and we're not still fetching one.
      // Otherwise it would flash over a thumbnail that's about to resolve (the
      // download can fail-fast offline before the cached thumbnail loads).
      if case .error = downloadState, image.image == nil, !image.isLoading {
        Label("Unable to load preview", systemImage: "eye.slash")
          .labelStyle(.iconOnly)
          .imageScale(.large)
          .frame(maxWidth: .infinity, alignment: .center)
      }
    }
    .padding(.vertical, 16)
    .background(Color(.systemGray6))
    .overlay(alignment: .bottom) {
      // Always mount the indicator while loaded so the glass effect can
      // settle against the final PDF background before the user sees it.
      // We then drive visibility with an opacity modifier rather than a
      // view-tree transition — the latter forces the glass material to
      // re-sample its backdrop on insertion, which reads as a brief dark
      // flash before it stabilises.
      if case .loaded(url: _, content: let content) = downloadState {
        HStack(spacing: 4) {
          if isRefreshing {
            ProgressView()
              .controlSize(.mini)
              .transition(.opacity)
          }
          switch content {
          case .pdf(let pdfDocument):
            Text(.app(.pageIndicator(currentPage + 1, pdfDocument.pageCount)))
          case .file(let url):
            // The file type, as the page count would be meaningless.
            Text(verbatim: url.pathExtension.uppercased())
          }
        }
        .animation(.easeOut(duration: 0.2), value: isRefreshing)
        .font(.caption2)
        .fontWeight(.semibold)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .backport.glassEffect(
          .regular, in: Capsule(), orFill: .ultraThinMaterial
        )
        .contentTransition(.numericText())
        .animation(.default, value: currentPage)
        .padding(.bottom, 24)
        .allowsHitTesting(false)
        .opacity(thumbnailHidden || content.isFile ? 1 : 0)
        .animation(.easeOut(duration: 0.2).delay(0.4), value: thumbnailHidden)
      }
    }

    .overlay {
      if showLoadingOverlay {
        VStack {
          Text(.app(.loading))
            .foregroundStyle(.primary)
          LinearProgressBar(mode: .indeterminate)
            .frame(width: 100)
        }
        .padding()
        .apply {
          if #available(iOS 26.0, *) {
            $0
              .padding(.horizontal, 20)
              .glassEffect()
          } else {
            $0.background(
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.thinMaterial)
            )
          }
        }
        .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.3), value: showLoadingOverlay)
    .animation(.easeOut(duration: Self.pdfFadeInDuration), value: downloadState)

    // Keyed on the version for the same reason as the list cell: a refresh in
    // an already-open detail view keeps this view's identity, so a bare
    // `.task` would leave the placeholder thumbnail on the previous version.
    .task(id: document.versionQueryID) {
      image.transaction = Transaction(animation: .linear(duration: 0.1))
      image.pipeline = store.imagePipeline
      do {
        try image.load(store.thumbnailImageRequest(for: document))
      } catch {
        Logger.shared.error("Error loading document thumbnail: \(error)")
      }
    }
    .task(id: downloadState) {
      // Synchronous resets first so a fast state flip clears stale flags
      // immediately, before the awaits below.
      if case .loading = downloadState {} else { showLoadingOverlay = false }
      if case .loaded = downloadState {} else { thumbnailHidden = false }

      // SwiftUI cancels this task when downloadState changes again or the
      // view disappears. The explicit checkCancellation after each sleep
      // closes a race where the timer fires at the same instant the state
      // flips: without it, sleep can return normally just before cancellation
      // arrives, and this body would clobber the flag the superseding task
      // just reset (e.g. leaving the loading overlay visible on top of an
      // already-loaded PDF).
      do {
        switch downloadState {
        case .loading:
          try await Task.sleep(for: Self.loadingOverlayDelay)
          try Task.checkCancellation()
          showLoadingOverlay = true
        case .loaded(url: _, content: .pdf):
          try await Task.sleep(for: .seconds(Self.pdfFadeInDuration))
          try Task.checkCancellation()
          thumbnailHidden = true
        case .loaded(url: _, content: .file), .initial, .error:
          break
        }
      } catch is CancellationError {
        // Superseded by a newer state — drop this run.
      } catch {
        Logger.shared.error("Unexpected error scheduling preview state: \(error)")
      }
    }
  }
}

struct PopupDocumentPreview: View {
  @Environment(DocumentStore.self) private var store
  @State private var viewModel = IntegratedDocumentPreviewModel()
  var document: Document

  @StateObject private var image = FetchImage()

  var body: some View {
    ZStack {

      switch viewModel.download {
      case .initial, .loading:
        image.image?
          .resizable()
          .scaledToFit()
          .blur(radius: 10)

      case .notPDF:
        if let thumbnail = image.image {
          thumbnail
            .resizable()
            .scaledToFit()
        } else if !image.isLoading {
          Image(systemName: "doc")
            .imageScale(.large)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
        }

      case .error:
        Label("Unable to load preview", systemImage: "eye.slash")
          .labelStyle(.iconOnly)
          .imageScale(.large)
          .frame(maxWidth: .infinity, alignment: .center)

      case .loaded(let pdfDocument):
        if let page = pdfDocument.page(at: 0) {
          let size = page.bounds(for: .trimBox).size
          PDFKitView(
            document: pdfDocument,
            displayMode: .singlePage,
            pageShadows: false,
            autoScales: true,
            userInteraction: false,
            displayPageBreaks: false,
            pageBreakMargins: .zero,
            pageIndex: 0
          )
          .aspectRatio(size.width / size.height, contentMode: .fill)
          .background(.white)
        }
      }
    }

    .transition(.opacity)
    .animation(.easeOut(duration: 0.8), value: viewModel.download)

    .task {
      await viewModel.loadDocument(
        store: store,
        document: document,
        pipeline: store.imagePipeline,
        image: image)
    }
  }
}

// MARK: - Previews

/// A stored PDF on screen while the download checks it: the spinner sits next
/// to the page count. The toggle shows the change in and out.
#Preview("Validating stored preview") {
  @Previewable @State var store = DocumentStore.preview()
  @Previewable @State var currentPage = 0
  @Previewable @State var isRefreshing = true

  let url = Bundle.main.url(forResource: "demo", withExtension: "pdf")!
  let pdfDocument = PDFDocument(url: url)!
  let document = Document(id: 1, title: "Stored preview", created: .now, tags: [])

  VStack {
    DocumentPreview(
      document: document,
      downloadState: .loaded(url: url, content: .pdf(pdfDocument)),
      isRefreshing: isRefreshing,
      currentPage: $currentPage)
    Toggle(isOn: $isRefreshing) { Text(verbatim: "Validating") }
      .padding(.horizontal)
  }
  .environment(store)
}

extension DocumentContent {
  fileprivate var isFile: Bool {
    if case .file = self { true } else { false }
  }
}
