import CoreGraphics
import Foundation
import ImageIO
import Persistence
import UniformTypeIdentifiers
import os

/// How the smaller copies of images are made, which are uploaded in place of
/// the images if the user chooses so. Other files are never changed.
public enum ImportReduction {
  /// The longer edge of an A4 page at 300 dpi, which text recognition needs.
  static let maxPixelSize = 3508
  static let quality = 0.6

  /// Writes a smaller copy of the image at `url` to `output`.
  /// - Returns: `false` if there is no smaller copy that shows the same: the
  ///   image is small already, has several pages, or cannot be read.
  static func write(imageAt url: URL, to output: URL) throws -> Bool {
    do {
      let (source, _) = try ImportJPEG.open(url)
      guard CGImageSourceGetCount(source) == 1 else { return false }
      try ImportJPEG.write(
        imageAt: url, to: output, quality: quality, maxPixelSize: maxPixelSize)
    } catch ImportImageError.unreadableImage {
      // The server may read it.
      return false
    }
    return try size(of: output) < size(of: url)
  }

  static func size(of url: URL) throws -> Int64 {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return attributes[.size] as? Int64 ?? 0
  }
}

extension PendingImportFileRecord {
  public var isImage: Bool { UTType(type)?.conforms(to: .image) == true }
}

extension PendingImport {
  public var hasImages: Bool { files.contains(where: \.isImage) }

  /// Whether smaller copies of the import's images are uploaded.
  public var isReduced: Bool { record.metadata.reducesImages && hasImages }

  /// Whether images that are not smaller copies are converted to JPEG for the
  /// PDF they become.
  public var convertsImages: Bool {
    isCombined && files.contains { $0.isImage && UTType($0.type) != .jpeg }
  }
}

extension ImportFileStore {
  /// What is uploaded for an image if smaller images are chosen, or `nil` if
  /// it was not made yet; see ``prepareReducedImages(of:)``.
  func reducedURL(for file: PendingImportFileRecord) -> URL? {
    ["jpg", (file.storedName as NSString).pathExtension]
      .map { reducedURL(for: file, pathExtension: $0) }
      .first { FileManager.default.fileExists(atPath: $0.path) }
  }

  func reducedURL(for file: PendingImportFileRecord, pathExtension: String) -> URL {
    directory(for: file.importId)
      .appendingPathComponent("\(file.id.uuidString)-reduced")
      .appendingPathExtension(pathExtension)
  }

  /// Makes the smaller copies of the import's images that do not exist yet,
  /// one at a time. An image of which there is no smaller copy is linked under
  /// the copy's name, so it is not tried again.
  public func prepareReducedImages(of pending: PendingImport) throws {
    for file in pending.files where file.isImage && reducedURL(for: file) == nil {
      try autoreleasepool {
        let source = url(for: file)
        // Renamed when complete. Another process may be making the same one.
        let partial = directory(for: file.importId)
          .appendingPathComponent(".\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: partial) }
        let target: URL
        if try ImportReduction.write(imageAt: source, to: partial) {
          target = reducedURL(for: file, pathExtension: "jpg")
        } else {
          try? FileManager.default.removeItem(at: partial)
          try FileManager.default.linkItem(at: source, to: partial)
          target = reducedURL(for: file, pathExtension: source.pathExtension)
        }
        do {
          try FileManager.default.moveItem(at: partial, to: target)
        } catch CocoaError.fileWriteFileExists {
          Logger.shared.info("Another process made the smaller image first")
        }
      }
    }
  }

  /// ``prepareReducedImages(of:)`` for several imports, off the main actor.
  public func reduceImages(of drafts: [PendingImport]) async throws {
    try await Task.detached(priority: .userInitiated) {
      for draft in drafts { try prepareReducedImages(of: draft) }
    }.value
  }

  /// The file that is uploaded for `file`, on its own or as a page of the PDF.
  public func uploadURL(for file: PendingImportFileRecord, of pending: PendingImport) -> URL {
    (pending.isReduced ? reducedURL(for: file) : nil) ?? url(for: file)
  }

  /// The size of what is uploaded for the import, without the little that
  /// making a PDF adds.
  public func uploadSize(of pending: PendingImport) -> Int64 {
    guard pending.isReduced else { return pending.byteSize }
    return pending.files.reduce(0) { sum, file in
      sum + ((try? ImportReduction.size(of: uploadURL(for: file, of: pending))) ?? file.byteSize)
    }
  }
}
