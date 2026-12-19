//
//  QuickLookView.swift
//  AppViews
//

import QuickLook
import SwiftUI

/// Embeds QuickLook's preview of one or several files, for documents PDFKit
/// can't open and for files being imported. QuickLook picks the viewer from
/// each URL's extension.
public struct QuickLookView: UIViewControllerRepresentable {
  /// A file to preview, and the name to show for it where the file's own
  /// name says nothing.
  public struct Item: Equatable, Sendable {
    public let url: URL
    public let title: String?

    public init(url: URL, title: String? = nil) {
      self.url = url
      self.title = title
    }
  }

  public let items: [Item]
  /// The item shown first.
  public let initialIndex: Int

  public init(url: URL) {
    self.init(items: [Item(url: url)])
  }

  public init(items: [Item], initialIndex: Int = 0) {
    self.items = items
    self.initialIndex = initialIndex
  }

  public func makeCoordinator() -> Coordinator {
    Coordinator(items: items)
  }

  public func makeUIViewController(context: Context) -> QLPreviewController {
    let controller = QLPreviewController()
    controller.dataSource = context.coordinator
    controller.currentPreviewItemIndex = initialIndex
    return controller
  }

  public func updateUIViewController(_ controller: QLPreviewController, context: Context) {
    guard context.coordinator.items != items else { return }
    context.coordinator.items = items
    controller.reloadData()
  }

  @MainActor
  public final class Coordinator: NSObject, QLPreviewControllerDataSource {
    var items: [Item]

    init(items: [Item]) {
      self.items = items
    }

    public func numberOfPreviewItems(in _: QLPreviewController) -> Int {
      items.count
    }

    public func previewController(
      _: QLPreviewController, previewItemAt index: Int
    ) -> any QLPreviewItem {
      PreviewItem(items[index])
    }
  }

  private final class PreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(_ item: Item) {
      previewItemURL = item.url
      previewItemTitle = item.title
    }
  }
}
