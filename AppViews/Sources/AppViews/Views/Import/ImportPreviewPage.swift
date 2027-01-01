//
//  ImportPreviewPage.swift
//  AppViews
//

import ImageIO
import PDFKit
import SwiftUI

/// A page of the preview: an image file, or a page of a PDF. Only its
/// proportions are known up front; ``ImportPreviewPageView`` draws it when it
/// comes near.
struct ImportPreviewPage: Hashable, Sendable {
  let url: URL
  /// The page's index in a PDF.
  let index: Int?
  let aspectRatio: CGFloat

  /// - Returns: `nil` if there is no image at `url`.
  init?(image url: URL) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
      let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
      width > 0, height > 0
    else { return nil }
    // Orientations from 5 on are turned by a quarter.
    let isTurned = (properties[kCGImagePropertyOrientation] as? Int ?? 1) > 4
    self.url = url
    index = nil
    aspectRatio = isTurned ? height / width : width / height
  }

  private init?(url: URL, index: Int, of page: PDFPage) {
    let size = page.bounds(for: .cropBox).size
    guard size.width > 0, size.height > 0 else { return nil }
    self.url = url
    self.index = index
    aspectRatio =
      page.rotation % 180 == 0 ? size.width / size.height : size.height / size.width
  }

  /// The pages of the PDF at `url`; none if it cannot be read or needs a
  /// password.
  @concurrent
  static func pages(ofPDF url: URL) async -> [ImportPreviewPage] {
    guard let document = PDFDocument(url: url), !document.isLocked else { return [] }
    return (0..<document.pageCount).compactMap { index in
      document.page(at: index).flatMap { ImportPreviewPage(url: url, index: index, of: $0) }
    }
  }
}

/// Draws the pages of previews, large enough for the page preview: one at a
/// time, since a scan in color can take tens of megabytes while it is drawn.
/// The ones used last stay in memory, up to a limit.
///
/// A `PDFView` takes several times the size of the images on a page: more than
/// a share extension has for a scan in color.
actor ImportPageImages {
  static let shared = ImportPageImages()

  /// The longer side of a page in pixels.
  private static let length = 1200

  private let cache: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.totalCostLimit = 25_000_000
    return cache
  }()

  func image(of page: ImportPreviewPage) -> UIImage? {
    let key = "\(page.url.path)#\(page.index ?? 0)" as NSString
    if let image = cache.object(forKey: key) { return image }
    guard !Task.isCancelled,
      let image = autoreleasepool(invoking: {
        page.index.map { Self.draw(page: $0, ofPDF: page.url) } ?? Self.decode(page.url)
      })
    else { return nil }
    cache.setObject(image, forKey: key, cost: Self.length * Self.length * 4)
    return image
  }

  private static func draw(page index: Int, ofPDF url: URL) -> UIImage? {
    // The page needs its document while it is drawn.
    guard let document = PDFDocument(url: url) else { return nil }
    return withExtendedLifetime(document) {
      document.page(at: index)?
        .thumbnail(of: CGSize(width: length, height: length), for: .cropBox)
    }
  }

  private static func decode(_ url: URL) -> UIImage? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: length,
    ]
    return CGImageSourceCreateWithURL(url as CFURL, nil)
      .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
      .map { UIImage(cgImage: $0) }
  }
}

struct ImportPreviewPageView: View {
  let page: ImportPreviewPage

  @State private var image: UIImage?

  var body: some View {
    Color.white
      .aspectRatio(page.aspectRatio, contentMode: .fit)
      .overlay {
        if let image {
          Image(uiImage: image)
            .resizable()
        }
      }
      .task(id: page) {
        let drawn = await ImportPageImages.shared.image(of: page)
        // The page may have gone while it was drawn, and stays in the stack.
        guard !Task.isCancelled else { return }
        image = drawn
      }
      // The lazy stack keeps the pages it made.
      .onDisappear { image = nil }
  }
}
