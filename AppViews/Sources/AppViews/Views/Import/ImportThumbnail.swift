//
//  ImportThumbnail.swift
//  AppViews
//

import QuickLookThumbnailing
import SwiftUI

/// A small rendering of a file being imported, from QuickLook, so it works
/// for every type the system can preview. Shows a document symbol until the
/// thumbnail is there, and for a file that is gone or has none. The page keeps
/// its proportions, centered in `size`.
public struct ImportThumbnail: View {
  let url: URL?
  let size: CGSize

  @State private var image: UIImage?
  @Environment(\.displayScale) private var displayScale

  public init(url: URL?, size: CGSize = CGSize(width: 52, height: 68)) {
    self.url = url
    self.size = size
  }

  private let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

  public var body: some View {
    Group {
      if let image {
        Image(uiImage: image)
          .resizable()
          .scaledToFit()
      } else {
        Image(systemName: "doc.text")
          .font(.title3)
          .foregroundStyle(.secondary)
          .frame(width: size.width, height: size.height)
          .background(Color(.secondarySystemFill))
      }
    }
    .clipShape(shape)
    .overlay(
      shape.strokeBorder(Color.primary.opacity(0.15), lineWidth: 1 / displayScale)
    )
    .frame(width: size.width, height: size.height)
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
