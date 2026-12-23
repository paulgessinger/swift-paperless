//
//  ImportStatusText.swift
//  AppViews
//

import AppShared
import DataModel
import Foundation
import Persistence
import SwiftUI

/// The wording of pending imports, shared by the Uploads screen and the Share
/// Extension's summary.
public enum ImportStatusText {
  /// A byte count like "2.4 MB".
  public static func size(_ bytes: Int64) -> String {
    bytes.formatted(.byteCount(style: .file))
  }

  /// The time for today, otherwise a day like "12 Dec" or "yesterday".
  public static func stamp(_ date: Date, now: Date = .now) -> String {
    let calendar = Calendar.current
    if calendar.isDate(date, inSameDayAs: now) {
      return date.formatted(date: .omitted, time: .shortened)
    }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
      calendar.isDate(date, inSameDayAs: yesterday)
    {
      let formatter = RelativeDateTimeFormatter()
      formatter.dateTimeStyle = .named
      return formatter.localizedString(from: DateComponents(day: -1))
    }
    return date.formatted(.dateTime.day().month(.abbreviated))
  }

  public static func joined(_ parts: [String?]) -> String {
    parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
  }

  public static func title(of item: ImportActivityItem) -> String {
    item.pending.displayTitle
  }

  /// Where an import came from, for those not added inside the app.
  public static func origin(of record: PendingImportRecord) -> String? {
    switch record.origin {
    case .app: nil
    case .scanner: String(localized: .imports(.originScanner))
    case .shareExtension: String(localized: .imports(.originShareSheet))
    case .intent: String(localized: .imports(.originShortcut))
    }
  }

  /// Pages for a document that has more than a size to tell, else its size.
  /// - Parameter size: the size of its smaller images, if those are uploaded.
  public static func extent(of pending: PendingImport, size bytes: Int64? = nil) -> String {
    if let pages = pending.pageCount, pages > 1 {
      return String(localized: .app(.pages(pages)))
    }
    return size(bytes ?? pending.byteSize)
  }

  /// The one-line reason an import did not go through.
  public static func reason(_ reason: ImportFailureReason) -> String {
    switch reason {
    case .noConnection: String(localized: .imports(.failureNoConnection))
    case .signIn: String(localized: .imports(.statusSignIn))
    case .unsupportedType(let ext?): String(localized: .imports(.failureUnsupportedType(ext)))
    case .unsupportedType(nil): String(localized: .imports(.failureUnsupportedTypeUnknown))
    case .tooLarge: String(localized: .imports(.failureTooLarge))
    case .serverStatus(let status): String(localized: .imports(.failureServerStatus(status)))
    case .noAnswer: String(localized: .imports(.failureNoAnswer))
    case .preparation: String(localized: .imports(.failurePreparation))
    case .processing: String(localized: .imports(.failureProcessing))
    case .duplicate(let id?): String(localized: .imports(.statusRejectedDuplicate(Int(id))))
    case .duplicate(nil): String(localized: .imports(.statusRejected))
    }
  }

  /// What the user can do about a reason, where there is something to say.
  public static func hint(_ reason: ImportFailureReason) -> String? {
    switch reason {
    case .unsupportedType: String(localized: .imports(.failureUnsupportedTypeHint))
    case .noAnswer: String(localized: .imports(.failureNoAnswerHint))
    default: nil
    }
  }

  /// The line under an upload's title.
  public static func subtitle(of item: ImportActivityItem, now: Date = .now) -> String {
    let pending = item.pending
    let record = pending.record
    switch item.attention {
    case .signIn:
      return joined([String(localized: .imports(.statusSignIn)), extent(of: pending)])
    case .failed:
      return ImportFailureReason(pending).map(reason)
        ?? String(localized: .imports(.statusUploadFailed))
    case .duplicate(let id):
      return String(localized: .imports(.statusRejectedDuplicate(Int(id))))
    case .rejected:
      return ImportFailureReason(pending).map(reason)
        ?? String(localized: .imports(.statusRejected))
    case .unconfirmed:
      return String(localized: .imports(.statusUnconfirmed))
    case nil:
      break
    }
    switch record.state {
    case .uploading:
      if let progress = item.progress, progress.totalBytes > 0 {
        return String(
          localized: .imports(
            .statusUploadingProgress(size(progress.sentBytes), size(progress.totalBytes))))
      }
      return String(localized: .imports(.statusUploading))
    case .queued:
      return joined([
        String(localized: .imports(.statusWaiting)), origin(of: record) ?? extent(of: pending),
      ])
    case .draft:
      return joined([
        String(
          localized: item.isLeftByShareExtension
            ? .imports(.statusDraftRecovered) : .imports(.statusDraftKept)),
        stamp(record.createdAt, now: now),
      ])
    case .accepted:
      return joined([
        String(
          localized: .imports(
            .statusUploadedAt(stamp(record.acceptedAt ?? record.updatedAt, now: now)))),
        item.task.map { $0.status.name.lowercased() },
      ])
    case .consumed:
      return joined([
        record.documentId.map { String(localized: .imports(.statusAdded(Int($0)))) },
        record.duplicateOf.map { String(localized: .imports(.statusDuplicateOf(Int($0)))) }
          ?? (record.finishedAt.map { stamp($0, now: now) }),
      ])
    case .failed, .rejected:
      return String(localized: .imports(.statusUploadFailed))
    }
  }
}

extension TaskStatus {
  public var name: String {
    let res: LocalizedStringResource =
      switch self {
      case .PENDING: .tasks(.statusPending)
      case .STARTED: .tasks(.statusStarted)
      case .SUCCESS: .tasks(.statusSuccess)
      case .FAILURE: .tasks(.statusFailure)
      case .RETRY: .tasks(.statusRetry)
      case .REVOKED: .tasks(.statusRevoked)
      case .UNKNOWN: .tasks(.statusUnknown)
      }
    return String(localized: res)
  }
}
