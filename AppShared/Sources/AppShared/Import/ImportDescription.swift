import DataModel
import Foundation
import Persistence
import UniformTypeIdentifiers

/// Why an import did not go through, reduced to what the UI words.
public enum ImportFailureReason: Equatable, Sendable {
  case noConnection
  case signIn
  /// The server refused the file's type. Holds the extension without its
  /// dot, or `nil` if the file has none.
  case unsupportedType(String?)
  case tooLarge
  /// Any other error status.
  case serverStatus(Int)
  /// The body was sent and no answer came back.
  case noAnswer
  /// The stored files could not be turned into an upload.
  case preparation
  /// The server's task failed.
  case processing
  case duplicate(of: UInt?)

  /// `nil` for an import without a recorded error.
  public init?(_ pending: PendingImport) {
    let record = pending.record
    guard let kind = record.errorKind else { return nil }
    switch kind {
    case .connectivity: self = .noConnection
    case .unauthorized: self = .signIn
    case .unknownOutcome: self = .noAnswer
    case .preparation: self = .preparation
    case .processing: self = .processing
    case .duplicate: self = .duplicate(of: record.duplicateOf)
    case .http:
      let status = record.errorStatus ?? 0
      if status == 413 {
        self = .tooLarge
      } else if status == 400, Self.namesUnsupportedType(record.errorMessage) {
        let ext = pending.files.first.map { ($0.originalFilename as NSString).pathExtension }
        self = .unsupportedType(ext.flatMap { $0.isEmpty ? nil : $0.lowercased() })
      } else {
        self = .serverStatus(status)
      }
    }
  }

  /// Paperless-ngx answers an upload it has no parser for with
  /// "File type … not supported".
  private static func namesUnsupportedType(_ message: String?) -> Bool {
    guard let message = message?.lowercased() else { return false }
    return message.contains("not supported") || message.contains("unsupported")
  }
}

extension PendingImport {
  /// The title as edited, or the first file's name where it is empty.
  public var displayTitle: String {
    let title = record.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? (files.first?.originalFilename ?? "") : title
  }

  public var byteSize: Int64 {
    files.reduce(0) { $0 + $1.byteSize }
  }

  /// The pages the uploaded document has, as far as the files tell: each
  /// image of a combined import is one. `nil` if a file's count is unknown.
  public var pageCount: Int? {
    var total = 0
    for file in files {
      guard let count = file.pageCount else { return nil }
      total += count
    }
    return files.isEmpty ? nil : total
  }

  /// Whether every file is an image.
  public var isImagesOnly: Bool {
    !files.isEmpty && files.allSatisfy(\.isImage)
  }

  /// Whether this is a scan whose pages are images, which are uploaded as one
  /// PDF however many there are.
  public var isScan: Bool { record.origin == .scanner && isImagesOnly }
}
