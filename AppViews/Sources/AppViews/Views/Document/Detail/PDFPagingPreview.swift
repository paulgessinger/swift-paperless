//
//  PDFPagingPreview.swift
//  AppViews
//

import PDFKit
import SwiftUI

private struct PDFPageView: View {
  let document: PDFDocument
  let pageIndex: Int
  let aspectRatio: CGFloat
  let onMake: ((UIView, Int) -> Void)?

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
        onMake?(view, pageIndex)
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

/// The pages of a PDF in a ``PagingPreview``.
public struct PDFPagingPreview: View {
  let document: PDFDocument
  @Binding var currentPage: Int

  let transitionID: AnyHashable?
  let transitionNamespace: Namespace.ID?
  let onMakePage: ((UIView, Int) -> Void)?
  let onTap: (() -> Void)?

  /// - Parameters:
  ///   - onMakePage: called with the view of a page, once created, and its index.
  ///   - onTap: called for a tap on the centred page.
  public init(
    document: PDFDocument, currentPage: Binding<Int>, transitionID: AnyHashable? = nil,
    transitionNamespace: Namespace.ID? = nil,
    onMakePage: ((UIView, Int) -> Void)? = nil, onTap: (() -> Void)? = nil
  ) {
    self.document = document
    _currentPage = currentPage
    self.transitionID = transitionID
    self.transitionNamespace = transitionNamespace
    self.onMakePage = onMakePage
    self.onTap = onTap
  }

  /// The horizontal margin beside the centred page.
  public static let pageInset: CGFloat = 80

  private func aspectRatio(for pageIndex: Int) -> CGFloat {
    guard let page = document.page(at: pageIndex) else { return 1.0 }
    let size = page.bounds(for: .trimBox).size
    return size.width / size.height
  }

  public var body: some View {
    PagingPreview(
      pageCount: document.pageCount, currentPage: $currentPage, transitionID: transitionID,
      transitionNamespace: transitionNamespace, onTap: onTap, aspectRatio: aspectRatio(for:)
    ) { index in
      PDFPageView(
        document: document, pageIndex: index, aspectRatio: aspectRatio(for: index),
        onMake: onMakePage)
    }
  }
}

/// Pages side by side, one centred at a time, with its neighbours showing at
/// the edges.
struct PagingPreview<Page: View>: View {
  let pageCount: Int
  @Binding var currentPage: Int
  let transitionID: AnyHashable?
  let transitionNamespace: Namespace.ID?
  /// Called for a tap on the centred page.
  let onTap: (() -> Void)?
  let aspectRatio: (Int) -> CGFloat
  /// A page, with its own rounded corners and border.
  @ViewBuilder let page: (Int) -> Page

  @State private var scrolledPage: Int? = 0

  private let pageSpacing: CGFloat = 16

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      LazyHStack(spacing: pageSpacing) {
        ForEach(0..<pageCount, id: \.self) { index in
          let isActive = index == (scrolledPage ?? 0)
          Button {
            onTap?()
          } label: {
            page(index)
              .containerRelativeFrame(.horizontal)
              .aspectRatio(aspectRatio(index), contentMode: .fit)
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
    .contentMargins(.horizontal, PDFPagingPreview.pageInset, for: .scrollContent)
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
