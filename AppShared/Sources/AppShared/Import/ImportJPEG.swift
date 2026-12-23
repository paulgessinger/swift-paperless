import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImportImageError: Error {
  case unreadableImage(URL)
  case cannotCreate(URL)
}

/// Converts images to JPEG without holding more of them in memory than needed.
enum ImportJPEG {
  /// Writes the image at `url` as a JPEG.
  /// - Parameter maxPixelSize: the length the longer edge is scaled down to if
  ///   it is longer.
  static func write(
    imageAt url: URL, to output: URL, quality: Double, maxPixelSize: Int? = nil
  ) throws {
    let (source, properties) = try open(url)
    guard
      let destination = CGImageDestinationCreateWithURL(
        output as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw ImportImageError.cannotCreate(output) }
    var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
    let edges = [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight]
    // ImageIO also scales up to the size it is given.
    if let maxPixelSize, edges.contains(where: { properties[$0] as? Int ?? 0 > maxPixelSize }) {
      options[kCGImageDestinationImageMaxPixelSize] = maxPixelSize
    }
    if isOpaqueRGBOrGray(properties) {
      CGImageDestinationAddImageFromSource(destination, source, 0, options as CFDictionary)
    } else {
      // Drawn in RGB on white, which decodes the image.
      guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
        let flat = flattened(image)
      else { throw ImportImageError.unreadableImage(url) }
      options[kCGImagePropertyOrientation] = properties[kCGImagePropertyOrientation]
      CGImageDestinationAddImage(destination, flat, options as CFDictionary)
    }
    guard CGImageDestinationFinalize(destination) else {
      throw ImportImageError.unreadableImage(url)
    }
  }

  static func open(_ url: URL) throws -> (CGImageSource, [CFString: Any]) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { throw ImportImageError.unreadableImage(url) }
    return (source, properties)
  }

  /// Whether an image can be converted without drawing it.
  static func isOpaqueRGBOrGray(_ properties: [CFString: Any]) -> Bool {
    isRGBOrGray(properties) && properties[kCGImagePropertyHasAlpha] as? Bool != true
  }

  static func isRGBOrGray(_ properties: [CFString: Any]) -> Bool {
    let model = properties[kCGImagePropertyColorModel] as? String
    return model == kCGImagePropertyColorModelRGB as String
      || model == kCGImagePropertyColorModelGray as String
  }

  private static func flattened(_ image: CGImage) -> CGImage? {
    let space =
      image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
      ?? CGColorSpace(name: CGColorSpace.sRGB)
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    guard let space,
      let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(bounds)
    context.draw(image, in: bounds)
    return context.makeImage()
  }
}
