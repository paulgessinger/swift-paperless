//
//  ImportIntake.swift
//  AppViews
//

import AppShared
import Foundation
import Persistence
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import os

public enum ImportIntakeError: LocalizedError {
  /// The database is the in-memory fallback, which takes no imports.
  case unavailable
  case noServer

  public var errorDescription: String? {
    String(localized: .imports(.intakeUnavailable))
  }
}

/// Turns what the user picked, scanned or shared into draft imports.
@MainActor
public enum ImportIntake {
  /// The types the file importer offers. The server decides what it accepts:
  /// Office documents need Tika there, and an upload it refuses says so.
  public static let fileTypes: [UTType] =
    [
      .pdf, .image, .plainText, .commaSeparatedText, .emailMessage, .rtf,
    ]
    + [
      "org.openxmlformats.wordprocessingml.document", "com.microsoft.word.doc",
      "org.openxmlformats.spreadsheetml.sheet", "com.microsoft.excel.xls",
      "org.openxmlformats.presentationml.presentation",
      "org.openxmlformats.presentationml.slideshow", "com.microsoft.powerpoint.ppt",
      "org.oasis-open.opendocument.text", "org.oasis-open.opendocument.spreadsheet",
      "org.oasis-open.opendocument.presentation", "org.oasis-open.opendocument.graphics",
    ].compactMap { UTType($0) }

  /// Copies `urls` into drafts for the store's active server, with the
  /// defaults a new import starts with. A selection of only images becomes
  /// one document if `combineImages` is set; anything else is one per file.
  ///
  /// - Parameter securityScoped: whether the URLs come from the file importer
  ///   and need their access started for the copy.
  public static func createDrafts(
    from urls: [URL], securityScoped: Bool = false,
    origin: PendingImportRecord.Origin = .app, sourceApp: String? = nil,
    combineImages: Bool = true, queue: ImportQueue?, store: DocumentStore
  ) async throws -> [PendingImport] {
    guard let queue else { throw ImportIntakeError.unavailable }
    guard let serverID = store.activeServerID else { throw ImportIntakeError.noServer }
    let accessed = securityScoped ? urls.filter { $0.startAccessingSecurityScopedResource() } : []
    defer { accessed.forEach { $0.stopAccessingSecurityScopedResource() } }

    let sources = urls.map { ImportSource(url: $0) }
    var metadata = await store.importDefaults()
    if metadata.reducesImages, !ImportMemory.allows(.reducing, on: urls) {
      metadata.reducesImages = false
    }
    Logger.shared.info("Creating drafts from \(urls.count) file(s)")
    let drafts = try await queue.store.createDrafts(
      documents: ImportGrouping.documents(for: sources, combineImages: combineImages),
      serverID: serverID, origin: origin, sourceApp: sourceApp, metadata: metadata)
    if metadata.reducesImages {
      do {
        try await queue.store.files.reduceImages(of: drafts)
      } catch {
        // Tried again for the upload.
        Logger.shared.error("Could not make smaller images: \(error)")
      }
    }
    return drafts
  }

  /// Writes the picked photos to temporary files in their original encoding,
  /// to be copied by ``createDrafts(from:securityScoped:origin:sourceApp:combineImages:queue:store:)``.
  /// They share a directory, which the caller removes.
  public static func files(from photos: [PhotosPickerItem]) async throws -> [URL] {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("photo-import-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var urls: [URL] = []
    for (index, item) in photos.enumerated() {
      // The encoded bytes, not `Image`: SwiftUI's importer returns nil for
      // some photos the picker delivers (#334).
      guard let data = try await item.loadTransferable(type: Data.self) else {
        Logger.shared.error(
          "loadTransferable returned nil, content types: \(item.supportedContentTypes)")
        throw DocumentImportError.nilTransferableImage
      }
      let type = item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .jpeg
      let name = photos.count > 1 ? "Photo \(index + 1)" : "Photo"
      let url = directory.appendingPathComponent(name)
        .appendingPathExtension(type.preferredFilenameExtension ?? "jpg")
      try data.write(to: url)
      urls.append(url)
    }
    return urls
  }
}
