//
//  PageZoomTransition.swift
//  swift-paperless
//

import PDFKit
import SwiftUI

/// The inline page views a full-screen preview can zoom out of, by page index.
@MainActor
final class PageZoomSource {
  private let views = NSMapTable<NSNumber, UIView>.strongToWeakObjects()

  func register(_ view: UIView, page: Int) {
    views.setObject(view, forKey: NSNumber(value: page))
  }

  func view(page: Int) -> UIView? {
    views.object(forKey: NSNumber(value: page))
  }
}

/// Zooms between an inline page and the same page in the full-screen preview.
///
/// SwiftUI's zoom matches the inline page with the whole screen, navigation bar
/// included, so the page shows twice at an offset while the two crossfade.
/// UIKit can match it with a rect inside the screen, but SwiftUI has no
/// parameter for that. Put this in the background of the presented content: it
/// replaces the transition of the controller SwiftUI presents.
@available(iOS 18.0, *)
struct PageZoomTransition: UIViewControllerRepresentable {
  let source: PageZoomSource
  let page: Int

  func makeUIViewController(context _: Context) -> Controller {
    Controller(source: source)
  }

  func updateUIViewController(_ controller: Controller, context _: Context) {
    controller.page = page
  }

  final class Controller: UIViewController {
    private let source: PageZoomSource
    var page = 0

    init(source: PageZoomSource) {
      self.source = source
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    // The first point at which the presented controller is an ancestor. UIKit
    // asks for the source view and the rect after this, for both directions.
    override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)

      var presented: UIViewController = self
      while let parent = presented.parent { presented = parent }

      let options = UIViewController.Transition.ZoomOptions()
      options.alignmentRectProvider = { [weak self] context in
        self?.pageRect(in: context.zoomedViewController.view)
      }
      presented.preferredTransition = .zoom(options: options) { [weak self] _ in
        guard let self else { return nil }
        return source.view(page: page)
      }
    }

    /// The page's frame in `root`, or nil if none of it is on screen, for
    /// example after jumping to a search result on another page.
    private func pageRect(in root: UIView) -> CGRect? {
      root.layoutIfNeeded()
      guard let pdfView = Self.pdfView(in: root), let page = pdfView.document?.page(at: page)
      else { return nil }
      let rect = root.convert(
        pdfView.convert(page.bounds(for: pdfView.displayBox), from: page), from: pdfView)
      return rect.intersects(root.bounds) ? rect : nil
    }

    private static func pdfView(in view: UIView) -> PDFView? {
      if let view = view as? PDFView { return view }
      for subview in view.subviews {
        if let found = pdfView(in: subview) { return found }
      }
      return nil
    }
  }
}
