import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Combines images into one PDF, a page per image at the image's pixel size.
///
/// JPEG and PNG data is embedded as it is: Quartz writes the image's own
/// compressed stream into the PDF when the image comes from a JPEG or PNG
/// data provider. Every other format (HEIC, TIFF, …) is converted to JPEG
/// once, which is the only lossy step.
public enum ImportPDFBuilder {
  public enum BuildError: Error {
    case unreadableImage(URL)
    case cannotCreate(URL)
  }

  /// Quality of the one JPEG conversion of a format PDF cannot embed.
  static let conversionQuality = 0.9

  public static func build(images: [URL], to output: URL) throws {
    guard let context = CGContext(output as CFURL, mediaBox: nil, nil) else {
      throw BuildError.cannotCreate(output)
    }
    for url in images {
      let (image, orientation) = try load(url)
      let size = CGSize(width: image.width, height: image.height)
      let transform = orientation.transform(for: size)
      var page = CGRect(origin: .zero, size: size).applying(transform)
      context.beginPage(mediaBox: &page)
      context.concatenate(transform)
      context.draw(image, in: CGRect(origin: .zero, size: size))
      context.endPage()
    }
    context.closePDF()
  }

  private static func load(_ url: URL) throws -> (CGImage, CGImagePropertyOrientation) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let typeIdentifier = CGImageSourceGetType(source) as String?,
      let type = UTType(typeIdentifier)
    else {
      throw BuildError.unreadableImage(url)
    }
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let orientation =
      (properties?[kCGImagePropertyOrientation] as? UInt32)
      .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up

    let image: CGImage?
    if type.conforms(to: .jpeg), let provider = CGDataProvider(url: url as CFURL) {
      image = CGImage(
        jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true,
        intent: .defaultIntent)
    } else if type.conforms(to: .png), let provider = CGDataProvider(url: url as CFURL) {
      image = CGImage(
        pngDataProviderSource: provider, decode: nil, shouldInterpolate: true,
        intent: .defaultIntent)
    } else {
      image = CGImageSourceCreateImageAtIndex(source, 0, nil).flatMap(jpegBacked)
    }
    guard let image else { throw BuildError.unreadableImage(url) }
    return (image, orientation)
  }

  /// The image re-encoded as JPEG and backed by that data, so the PDF embeds
  /// the JPEG stream instead of the decoded pixels.
  private static func jpegBacked(_ image: CGImage) -> CGImage? {
    let data = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        data, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(
      destination, image,
      [kCGImageDestinationLossyCompressionQuality: conversionQuality] as CFDictionary)
    guard CGImageDestinationFinalize(destination),
      let provider = CGDataProvider(data: data)
    else { return nil }
    return CGImage(
      jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true,
      intent: .defaultIntent)
  }
}

extension CGImagePropertyOrientation {
  /// Maps the stored pixels, drawn in a `size` rectangle at the origin, to the
  /// upright image, again with its lower left corner at the origin.
  fileprivate func transform(for size: CGSize) -> CGAffineTransform {
    let (w, h) = (size.width, size.height)
    return switch self {
    case .up: .identity
    case .upMirrored: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
    case .down: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
    case .downMirrored: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
    // Stored rotated 90° counter-clockwise: turn clockwise to show upright.
    case .right: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
    case .left: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
    case .leftMirrored: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
    case .rightMirrored: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    }
  }
}
