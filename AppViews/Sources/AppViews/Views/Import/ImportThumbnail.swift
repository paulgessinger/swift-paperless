//
//  ImportThumbnail.swift
//  AppViews
//

import QuickLookThumbnailing
import SwiftUI

/// A small rendering of a file being imported, from QuickLook, so it works
/// for every type the system can preview. Shows a document symbol until the
/// thumbnail is there, and for a file that is gone or has none.
public struct ImportThumbnail: View {
  let url: URL?
  let size: CGSize

  @State private var image: UIImage?
  @Environment(\.displayScale) private var displayScale

  public init(url: URL?, size: CGSize = CGSize(width: 52, height: 68)) {
    self.url = url
    self.size = size
  }

  public var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(Color(.secondarySystemFill))
      if let image {
        Image(uiImage: image)
          .resizable()
          .scaledToFill()
      } else {
        Image(systemName: "doc.text")
          .font(.title3)
          .foregroundStyle(.secondary)
      }
    }
    .frame(width: size.width, height: size.height)
    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1 / displayScale)
    )
    .accessibilityHidden(true)
    .task(id: url) {
      image = nil
      guard let url else { return }
      let request = QLThumbnailGenerator.Request(
        fileAt: url, size: size, scale: displayScale, representationTypes: .thumbnail)
      image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        .uiImage
    }
  }
}
