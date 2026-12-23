//
//  Import.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 29.04.2024.
//

import AppShared
import Foundation
import PDFKit
import PhotosUI
import SwiftUI
import UIKit
import os

// @TODO: UIImage not available on macOS

public enum DocumentImportError: LocalizedError {
  case photosReceivalFailed
  case nilTransferableImage
  case imageRenderFailed
  case pdfWriteFailed
  case pdfCreatePageFailed

  public var errorDescription: String? {
    switch self {
    case .photosReceivalFailed, .nilTransferableImage, .imageRenderFailed:
      String(localized: .app(.photosReceivalFailed))
    case .pdfCreatePageFailed:
      String(localized: .app(.documentScanErrorCreatePageFailed))
    case .pdfWriteFailed:
      String(localized: .app(.documentScanErrorWriteFailed))
    }
  }
}

@MainActor
public func createPDFFrom(photos: [PhotosPickerItem]) async throws -> URL {
  Logger.shared.debug("Creating PDF from \(photos.count) PhotosPickerItems")
  var images: [UIImage] = []
  for item in photos {
    // Load the encoded bytes rather than `Image`: SwiftUI's `Image` importer
    // returns nil for some photos the picker delivers (#334).
    guard let data = try await item.loadTransferable(type: Data.self) else {
      Logger.shared.error(
        "loadTransferable returned nil instead of data, content types: \(item.supportedContentTypes)"
      )
      throw DocumentImportError.nilTransferableImage
    }

    guard let uiImage = UIImage(data: data) else {
      Logger.shared.error(
        "Could not decode \(data.count) bytes of picked photo, content types: \(item.supportedContentTypes)"
      )
      throw DocumentImportError.imageRenderFailed
    }
    images.append(uiImage)
  }

  return try createPDFFrom(images: images)
}

public func formattedImportFilename(prefix: String = "Scan") -> String {
  let date = Date().formatted(
    .verbatim(
      "\(year: .extended())-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .oneBased)).\(minute: .twoDigits).\(second: .twoDigits)",
      timeZone: TimeZone.current,
      calendar: .current
    ))

  return "\(prefix) \(date)"
}

public func createPDFFrom(images: [UIImage]) throws -> URL {
  let pdfDocument = PDFDocument()
  for i in 0..<images.count {
    if let pdfPage = PDFPage(image: images[i]) {
      pdfDocument.insert(pdfPage, at: i)
    } else {
      throw DocumentImportError.pdfCreatePageFailed
    }
  }

  let url = FileManager.default.temporaryDirectory
    .appending(component: formattedImportFilename())
    .appendingPathExtension("pdf")

  if pdfDocument.write(to: url) {
    return url
  } else {
    throw DocumentImportError.pdfWriteFailed
  }
}
