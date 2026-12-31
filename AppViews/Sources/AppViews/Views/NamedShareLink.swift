//
//  NamedShareLink.swift
//  AppShared
//

import AppShared
import Common
import SwiftUI
import UIKit
import os

/// Identifies a file to be shared along with the display name the share
/// sheet should show ("Save to Files" suggested filename, AirDrop label,
/// etc.). Conforms to `Identifiable` so it can drive `.sheet(item:)`. A
/// fresh `id` per construction means tapping the same file twice in a row
/// re-presents the sheet.
public struct NamedShareItem: Identifiable, Sendable {
  public let id = UUID()
  public let url: URL
  public let name: String

  public init(url: URL, name: String) {
    self.url = url
    self.name = name
  }
}

extension View {
  /// Presents the system share sheet when `item` becomes non-nil, with the
  /// file staged under the caller-supplied name (see ``NamedFileLink``).
  ///
  /// Attach to a view *outside* any `Menu` — SwiftUI menus flatten their
  /// content into UIKit menu items and discard `.sheet` modifiers attached
  /// to those items. The trigger inside the menu is a plain `Button` that
  /// assigns the item; this modifier is what actually drives the sheet.
  public func namedShareSheet(item: Binding<NamedShareItem?>) -> some View {
    sheet(item: item) { item in
      NamedShareSheet(url: item.url, name: item.name)
    }
  }
}

private struct NamedShareSheet: UIViewControllerRepresentable {
  let url: URL
  let name: String

  func makeUIViewController(context _: Context) -> UIActivityViewController {
    UIActivityViewController(
      activityItems: [NamedShareItemSource(url: url, name: name)], applicationActivities: nil)
  }

  func updateUIViewController(_: UIActivityViewController, context _: Context) {}
}

/// Hands the file to the chosen app, under the name that app should get.
private final class NamedShareItemSource: NSObject, UIActivityItemSource {
  private let name: String
  private let staged: URL

  init(url: URL, name: String) {
    self.name = name
    // "Save to Files", AirDrop and friends name the file after the URL;
    // `NSItemProvider.suggestedName` is ignored by Files.
    staged = NamedFileLink.stage(url, as: name) ?? url
  }

  func activityViewControllerPlaceholderItem(_: UIActivityViewController) -> Any {
    staged
  }

  func activityViewController(
    _: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?
  ) -> Any? {
    if let activityType {
      // Also asked for activities the user has not picked, such as Copy.
      Logger.shared.info("File requested for \(activityType.rawValue, privacy: .public)")
    }
    guard
      let replacement = ShareTarget.replacementName(
        for: name, activityType: activityType?.rawValue)
    else { return staged }
    // Linked from the staged file: the stored one may have been replaced or
    // removed since the sheet opened.
    return NamedFileLink.stage(staged, as: replacement) ?? staged
  }
}
