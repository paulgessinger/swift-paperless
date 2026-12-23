import Foundation
import ImageIO
import UniformTypeIdentifiers
import os

/// Whether the memory this process has left is enough to work on imported
/// files. iOS ends a share extension that goes over its limit, which depends
/// on the device: 220 MB on an iPhone 18 Pro.
///
/// The needs are rough estimates from an image's header, based on measured
/// peaks, so work that is allowed can still go over.
/// Files are worked on one at a time, so the largest one decides.
public enum ImportMemory {
  public enum Work {
    /// Showing the file at screen size.
    case preview
    /// Making it a page of a PDF; see ``ImportPDFBuilder``.
    case combining
    /// Making a smaller copy of an image; see ``ImportReduction``.
    case reducing
  }

  /// What is left for the rest of the process, in bytes.
  static let reserve = 30_000_000

  /// The bytes left until iOS ends the process, or `nil` where that is not
  /// known, as in the simulator.
  public static var available: Int? {
    #if os(iOS)
      let bytes = os_proc_available_memory()
      return bytes > 0 ? bytes : nil
    #else
      return nil
    #endif
  }

  public static func allows(
    _ work: Work, on files: [URL], available: Int? = ImportMemory.available
  ) -> Bool {
    guard let available else { return true }
    return files.allSatisfy { need(for: work, on: $0) + reserve <= available }
  }

  /// The memory `work` takes at its peak, in bytes.
  static func need(for work: Work, on url: URL) -> Int {
    // Enough to scale down an image that can be decoded in parts, and to draw a
    // PDF's page at screen size.
    let base = 40_000_000
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let type = (CGImageSourceGetType(source) as String?).flatMap({ UTType($0) }),
      type.conforms(to: .image),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return base }

    let pixels = width * height
    let bytesPerPixel =
      switch work {
      case .preview: isDecodedInParts(type, properties) ? 0 : 8
      case .combining where !ImportJPEG.isOpaqueRGBOrGray(properties): 12
      case .combining where type == .jpeg: 0
      case .combining where type == .heic: 1
      case .reducing where !ImportJPEG.isOpaqueRGBOrGray(properties): 12
      case .reducing where [.jpeg, .heic].contains(type): 0
      case .combining, .reducing: 4
      }
    // The smaller image, decoded.
    let output = work == .reducing ? 50_000_000 : 0
    return base + output + pixels * bytesPerPixel
  }

  private static func isDecodedInParts(_ type: UTType, _ properties: [CFString: Any]) -> Bool {
    let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any]
    let interlace = png?[kCGImagePropertyPNGInterlaceType] as? Int ?? 0
    return [.jpeg, .heic, .tiff, .bmp].contains(type) || (type == .png && interlace == 0)
  }
}
