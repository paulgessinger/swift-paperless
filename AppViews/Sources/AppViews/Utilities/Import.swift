//
//  Import.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 29.04.2024.
//

import AppShared
import Foundation

public enum DocumentImportError: LocalizedError {
  case photosReceivalFailed
  case nilTransferableImage
  case pdfWriteFailed
  case pdfCreatePageFailed

  public var errorDescription: String? {
    switch self {
    case .photosReceivalFailed, .nilTransferableImage:
      String(localized: .app(.photosReceivalFailed))
    case .pdfCreatePageFailed:
      String(localized: .app(.documentScanErrorCreatePageFailed))
    case .pdfWriteFailed:
      String(localized: .app(.documentScanErrorWriteFailed))
    }
  }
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
