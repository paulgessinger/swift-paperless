import Common
import CoreGraphics
import Foundation
import ImageIO
import Persistence
import UniformTypeIdentifiers
import os

/// A file to copy into a pending import.
public struct ImportSource: Sendable {
  public var url: URL
  /// The name to show and upload under; the URL's last component if `nil`.
  public var filename: String?
  /// The file's type; read from the file, then from its extension, if `nil`.
  public var type: UTType?

  public init(url: URL, filename: String? = nil, type: UTType? = nil) {
    self.url = url
    self.filename = filename
    self.type = type
  }
}

/// The files of pending imports: `<root>/<import id>/<file id>.<ext>`, in the
/// app-group container so the app and the Share Extension both read them.
///
/// A directory belongs to the `pending_import` row of the same id and is
/// removed with it. Directory and row are not written atomically, so
/// ``removeOrphans(keeping:now:)`` deletes the directories no row accounts
/// for: after a crash between the two, and after a server removal cascaded
/// its rows away.
public struct ImportFileStore: Sendable {
  public enum StoreError: Error {
    case appGroupUnavailable
    case fileMissing(URL)
  }

  /// Marks a directory whose row may not be written yet. Without it
  /// ``removeOrphans(keeping:now:)`` in one process could delete what
  /// ``ingest(_:importID:)`` in another has just copied.
  static let incomingMarker = ".incoming"

  /// Starts the name of a directory that has no marker yet.
  static let stagingPrefix = ".staging-"

  /// How long a marker protects a directory. The marker of a process that
  /// died before writing the row outlives it, and the directory goes then.
  static let incomingGrace: TimeInterval = 3600

  /// The PDF built from an import's images for an upload.
  static let payloadName = "payload.pdf"

  /// The same, built from the smaller copies of the images.
  static let reducedPayloadName = "payload-reduced.pdf"

  /// The request body of an upload on the background session.
  static let uploadBodyName = "upload.multipart"

  public let root: URL

  /// The store in the app-group container.
  public init(appGroupIdentifier: String = AppGroup.identifier) throws {
    guard let container = AppGroup.container(identifier: appGroupIdentifier) else {
      throw StoreError.appGroupUnavailable
    }
    try self.init(root: AppGroup.Layout.imports(in: container))
  }

  /// A store under `root`, for tests.
  public init(root: URL) throws {
    self.root = root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    // Like the database: a restored backup would hold files without rows.
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var url = root
    try? url.setResourceValues(values)
  }

  // MARK: - Paths

  public func directory(for importID: UUID) -> URL {
    root.appendingPathComponent(importID.uuidString, isDirectory: true)
  }

  public func url(for file: PendingImportFileRecord) -> URL {
    directory(for: file.importId).appendingPathComponent(file.storedName)
  }

  /// Where the PDF built for an import's upload is kept. It stays until the
  /// import is removed, so a later check against the server hashes the bytes
  /// that were sent. An import's files never change.
  public func payloadURL(for importID: UUID, reduced: Bool = false) -> URL {
    directory(for: importID).appendingPathComponent(
      reduced ? Self.reducedPayloadName : Self.payloadName)
  }

  /// Where the request body of a background upload is kept while it is sent.
  /// The system reads it after the app is gone, so not a temporary file.
  public func uploadBodyURL(for importID: UUID) -> URL {
    directory(for: importID).appendingPathComponent(Self.uploadBodyName)
  }

  // MARK: - Writing

  /// Copies `sources` into a new directory for `importID` and describes them
  /// as file rows, in order. The originals are left alone.
  ///
  /// The directory is marked as incoming: call ``finishIngest(importID:)``
  /// once the rows are written. On a throw nothing is left behind.
  public func ingest(
    _ sources: [ImportSource], importID: UUID
  ) throws -> [PendingImportFileRecord] {
    try createIncomingDirectory(importID)
    do {
      return try sources.enumerated().map { index, source in
        let id = UUID()
        let filename = (source.filename ?? source.url.lastPathComponent)
          .precomposedStringWithCanonicalMapping
        let pathExtension = (filename as NSString).pathExtension
        let type =
          source.type
          ?? (try? source.url.resourceValues(forKeys: [.contentTypeKey]).contentType)
          ?? UTType(filenameExtension: pathExtension) ?? .data
        let storedExtension =
          pathExtension.isEmpty ? type.preferredFilenameExtension : pathExtension
        let storedName = [id.uuidString, storedExtension].compactMap(\.self).joined(separator: ".")
        let target = directory(for: importID).appendingPathComponent(storedName)
        try FileManager.default.copyItem(at: source.url, to: target)
        let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return PendingImportFileRecord(
          id: id, importId: importID, position: index, originalFilename: filename,
          storedName: storedName, byteSize: Int64(size),
          pageCount: Self.pageCount(of: target, type: type), type: type.identifier)
      }
    } catch {
      remove(importID: importID)
      throw error
    }
  }

  /// Gives `files` of other imports to a new directory for `importID`, in the
  /// given order, and describes them as that import's file rows.
  ///
  /// The files are hard-linked, not moved, so the source directories stay
  /// complete until their rows are replaced and they are removed. Marked as
  /// incoming like ``ingest(_:importID:)``.
  public func adopt(
    _ files: [PendingImportFileRecord], importID: UUID
  ) throws -> [PendingImportFileRecord] {
    try createIncomingDirectory(importID)
    do {
      return try files.enumerated().map { index, file in
        var adopted = file
        adopted.id = UUID()
        adopted.importId = importID
        adopted.position = index
        let source = url(for: file)
        guard FileManager.default.fileExists(atPath: source.path) else {
          throw StoreError.fileMissing(source)
        }
        try FileManager.default.linkItem(at: source, to: url(for: adopted))
        if let reduced = reducedURL(for: file) {
          try FileManager.default.linkItem(
            at: reduced, to: reducedURL(for: adopted, pathExtension: reduced.pathExtension))
        }
        return adopted
      }
    } catch {
      remove(importID: importID)
      throw error
    }
  }

  /// Declares the rows of an ingested or adopted import written.
  public func finishIngest(importID: UUID) {
    try? FileManager.default.removeItem(
      at: directory(for: importID).appendingPathComponent(Self.incomingMarker))
  }

  /// Removes an import's directory. Missing is fine.
  public func remove(importID: UUID) {
    let directory = directory(for: importID)
    guard FileManager.default.fileExists(atPath: directory.path) else { return }
    do {
      try FileManager.default.removeItem(at: directory)
    } catch {
      Logger.shared.error("Could not remove import directory \(importID): \(error)")
    }
  }

  /// Removes the request body of an upload that ended. Missing is fine.
  public func removeUploadBody(importID: UUID) {
    try? FileManager.default.removeItem(at: uploadBodyURL(for: importID))
  }

  /// Removes every directory whose import is not in `importIDs`, except those
  /// still marked as incoming within the grace period.
  ///
  /// The directories are listed before `importIDs` is evaluated. A directory
  /// listed without a marker had its row written before the listing, so the
  /// ids read afterwards include it.
  /// - Returns: the removed import ids.
  @discardableResult
  public func removeOrphans(
    keeping importIDs: () async throws -> Set<UUID>, now: Date = .now
  ) async rethrows -> [UUID] {
    let candidates = unmarkedDirectories(now: now)
    let keep = try await importIDs()
    let orphans = candidates.filter { !keep.contains($0) }
    for id in orphans {
      remove(importID: id)
    }
    return orphans
  }

  /// The import directories without a live incoming marker.
  private func unmarkedDirectories(now: Date) -> [UUID] {
    let entries =
      (try? FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil)) ?? []
    return entries.compactMap { entry in
      guard let id = UUID(uuidString: entry.lastPathComponent) else { return nil }
      let marker = entry.appendingPathComponent(Self.incomingMarker)
      if let created = try? marker.resourceValues(forKeys: [.contentModificationDateKey])
        .contentModificationDate, now.timeIntervalSince(created) < Self.incomingGrace
      {
        return nil
      }
      return id
    }
  }

  /// The directory gets its name with the marker already in it, so
  /// ``removeOrphans(keeping:now:)`` never sees it without.
  private func createIncomingDirectory(_ importID: UUID) throws {
    let staged = root.appendingPathComponent(
      Self.stagingPrefix + importID.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
    try Data().write(to: staged.appendingPathComponent(Self.incomingMarker))
    try FileManager.default.moveItem(at: staged, to: directory(for: importID))
  }

  /// Pages of a PDF or a TIFF, one for any other image, unknown for anything
  /// else.
  static func pageCount(of url: URL, type: UTType) -> Int? {
    if type.conforms(to: .pdf) {
      return CGPDFDocument(url as CFURL)?.numberOfPages
    }
    if type.conforms(to: .tiff), let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
      return max(1, CGImageSourceGetCount(source))
    }
    return type.conforms(to: .image) ? 1 : nil
  }
}
