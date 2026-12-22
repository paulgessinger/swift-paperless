//
//  ShareAttachmentLoader.swift
//  ShareExtension
//

import AppShared
import AppViews
import UIKit
import UniformTypeIdentifiers
import os

/// Turns the shared items into files the import queue can copy.
@MainActor
enum ShareAttachmentLoader {
  enum Failure: Error {
    case noAttachments
    case invalidAttachment
  }

  /// One file per attachment, in a temporary directory, named as the provider
  /// suggests. Throws if there is none or one cannot be read.
  static func files(from attachments: [NSItemProvider]) async throws -> [URL] {
    guard !attachments.isEmpty else { throw Failure.noAttachments }
    var urls: [URL] = []
    for (index, attachment) in attachments.enumerated() {
      Logger.shared.info(
        "Attachment #\(index): \(attachment.registeredTypeIdentifiers, privacy: .public)")
      guard let type = acceptedType(of: attachment) else {
        Logger.shared.error("Attachment #\(index) has no accepted type")
        throw Failure.invalidAttachment
      }
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        urls.append(try await file(from: attachment, type: type, directory: directory))
      } catch {
        Logger.shared.error("Unable to load attachment #\(index): \(error)")
        throw Failure.invalidAttachment
      }
    }
    return urls
  }

  /// The provider's first type that the app imports, which is its most
  /// specific one.
  private static func acceptedType(of attachment: NSItemProvider) -> UTType? {
    attachment.registeredTypeIdentifiers.lazy
      .compactMap { UTType($0) }
      .first { type in ImportIntake.fileTypes.contains { type.conforms(to: $0) } }
  }

  private static func target(
    in directory: URL, name: String?, fallback: String, type: UTType, sourceExtension: String = ""
  ) -> URL {
    let ext = sourceExtension.isEmpty ? type.preferredFilenameExtension ?? "" : sourceExtension
    let base = name.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    var url = directory.appendingPathComponent(base.replacingOccurrences(of: "/", with: "-"))
    if !ext.isEmpty, url.pathExtension.lowercased() != ext.lowercased() {
      url.appendPathExtension(ext)
    }
    return url
  }

  private static func file(
    from attachment: NSItemProvider, type: UTType, directory: URL
  ) async throws -> URL {
    let name = attachment.suggestedName
    do {
      return try await withCheckedThrowingContinuation { continuation in
        // The file only exists until the handler returns, so it is copied
        // there.
        _ = attachment.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
          guard let url else {
            continuation.resume(throwing: error ?? Failure.invalidAttachment)
            return
          }
          do {
            let copy = target(
              in: directory, name: name,
              fallback: url.deletingPathExtension().lastPathComponent, type: type,
              sourceExtension: url.pathExtension)
            try FileManager.default.copyItem(at: url, to: copy)
            continuation.resume(returning: copy)
          } catch {
            continuation.resume(throwing: error)
          }
        }
      }
    } catch {
      // Some apps share an image or data object with no file behind it.
      Logger.shared.info("No file representation (\(error)), loading the item")
      return try await item(from: attachment, type: type, name: name, directory: directory)
    }
  }

  private static func item(
    from attachment: NSItemProvider, type: UTType, name: String?, directory: URL
  ) async throws -> URL {
    let fallback = formattedImportFilename(prefix: "Import")
    switch try await attachment.loadItem(forTypeIdentifier: type.identifier, options: nil) {
    case let url as URL:
      let copy = target(
        in: directory, name: name, fallback: url.deletingPathExtension().lastPathComponent,
        type: type, sourceExtension: url.pathExtension)
      try FileManager.default.copyItem(at: url, to: copy)
      return copy
    case let data as Data:
      let url = target(in: directory, name: name, fallback: fallback, type: type)
      try data.write(to: url)
      return url
    case let image as UIImage:
      guard let data = image.pngData() else { throw Failure.invalidAttachment }
      let url = target(in: directory, name: name, fallback: fallback, type: .png)
      try data.write(to: url)
      return url
    default:
      throw Failure.invalidAttachment
    }
  }
}
