import Common
import CryptoKit
import DataModel
import Foundation
import Networking
import Persistence
import UniformTypeIdentifiers

public enum ImportPayloadError: Error, Equatable {
  case noFiles
  case fileMissing(String)
  /// Several files that are not all images cannot become one document.
  case cannotCombine
}

extension PendingImport {
  /// Whether the import's files are sent as one PDF built from them.
  public var isCombined: Bool { files.count > 1 }

  /// The filename the upload is sent under: the source file's, or one made
  /// from the title when there is one and the original name is not asked for.
  /// A combined import is a PDF named after its first file.
  ///
  /// An empty title is not sent, so the server titles the document from this
  /// name unless its rules assign one.
  public var uploadFilename: String {
    let original = files.first?.originalFilename ?? "document"
    let pathExtension = isCombined ? "pdf" : (original as NSString).pathExtension
    let title = record.metadata.title
    let stem =
      record.metadata.useOriginalFilename || title.isEmpty
      ? (original as NSString).deletingPathExtension : title.slugify()
    let filename = pathExtension.isEmpty ? stem : "\(stem).\(pathExtension)"
    return filename.precomposedStringWithCanonicalMapping
  }

  /// The metadata as the document to create.
  public var protoDocument: ProtoDocument {
    let metadata = record.metadata
    var document = ProtoDocument(
      title: metadata.title, asn: metadata.asn, documentType: metadata.documentType?.id,
      correspondent: metadata.correspondent?.id, tags: metadata.tags.map(\.id),
      created: metadata.created, storagePath: metadata.storagePath?.id)
    document.customFields = CustomFieldRawEntryList(
      metadata.customFields.map { CustomFieldRawEntry(field: $0.field.id, value: $0.value) })
    return document
  }
}

extension ImportFileStore {
  /// The file an upload of `pending` sends, if it exists: the stored file of
  /// a single-file import, or the PDF an earlier attempt built.
  func existingPayload(for pending: PendingImport) -> URL? {
    let url: URL? =
      pending.isCombined ? payloadURL(for: pending.id) : pending.files.first.map(url(for:))
    return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
  }

  /// The file to upload for `pending`, building the combined PDF if it is not
  /// there yet.
  func preparePayload(for pending: PendingImport) throws -> URL {
    guard let first = pending.files.first else { throw ImportPayloadError.noFiles }
    for file in pending.files
    where !FileManager.default.fileExists(atPath: url(for: file).path) {
      throw ImportPayloadError.fileMissing(file.originalFilename)
    }
    guard pending.isCombined else { return url(for: first) }
    if let existing = existingPayload(for: pending) { return existing }
    guard pending.files.allSatisfy({ UTType($0.type)?.conforms(to: .image) == true }) else {
      throw ImportPayloadError.cannotCombine
    }
    let payload = payloadURL(for: pending.id)
    // Built next to its place and renamed, so a file at the payload's path is
    // complete.
    let partial = payload.appendingPathExtension("partial")
    try ImportPDFBuilder.build(images: pending.files.map(url(for:)), to: partial)
    _ = try FileManager.default.replaceItemAt(payload, withItemAt: partial)
    return payload
  }
}

enum ImportChecksum {
  /// The file's checksum as either server generation computes it: SHA-256
  /// from paperless-ngx 3.0, MD5 before, in lowercase hex. A 3.0 server keeps
  /// MD5 for documents whose file was missing when it upgraded.
  static func candidates(of file: URL) throws -> [String] {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var sha256 = SHA256()
    var md5 = Insecure.MD5()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
      sha256.update(data: chunk)
      md5.update(data: chunk)
    }
    return [sha256.finalize().hex, md5.finalize().hex]
  }
}

extension Sequence<UInt8> {
  fileprivate var hex: String {
    map { String(format: "%02x", $0) }.joined()
  }
}

/// What a failed upload attempt means for its import.
enum ImportUploadOutcome: Equatable {
  /// Nothing changed on the server; the import is queued again.
  case postpone(ImportFailure)
  /// The import waits for the user.
  case fail(ImportFailure)

  /// Classifies the error of an upload of which `bytesSent` body bytes left
  /// the device.
  ///
  /// The server counts as not reached only when the failure is of the
  /// connectivity class and no body byte was sent. Once bytes were sent and no
  /// answer came, the outcome is unknown: the document may exist.
  static func classify(_ error: any Error, bytesSent: Int64) -> ImportUploadOutcome {
    let sentNothing = bytesSent == 0
    if error.isCancellationError {
      return sentNothing
        ? .postpone(ImportFailure(kind: .connectivity, serverReached: false))
        : .fail(ImportFailure(kind: .unknownOutcome, serverReached: true))
    }
    if error is DocumentCreateError {
      return .fail(
        ImportFailure(
          kind: .http, status: HTTPStatusCode.contentTooLarge.rawValue, serverReached: true))
    }
    guard let request = error as? RequestError else {
      return .fail(
        ImportFailure(
          kind: sentNothing ? .preparation : .unknownOutcome,
          message: error.localizedDescription, serverReached: !sentNothing))
    }
    switch request {
    case .unauthorized(let detail):
      return .postpone(
        ImportFailure(
          kind: .unauthorized, message: detail, status: HTTPStatusCode.unauthorized.rawValue,
          serverReached: true))
    case .connectivity(_, _, let detail):
      return sentNothing
        ? .postpone(ImportFailure(kind: .connectivity, message: detail, serverReached: false))
        : .fail(ImportFailure(kind: .unknownOutcome, message: detail, serverReached: true))
    case .forbidden(let detail):
      return .fail(
        ImportFailure(
          kind: .http, message: detail, status: HTTPStatusCode.forbidden.rawValue,
          serverReached: true))
    case .unexpectedStatusCode(let code, let detail):
      return .fail(
        ImportFailure(kind: .http, message: detail, status: code.rawValue, serverReached: true))
    case .unsupportedVersion:
      return .fail(
        ImportFailure(
          kind: .http, status: HTTPStatusCode.notAcceptable.rawValue, serverReached: true))
    case .certificate(let detail):
      // Trying again fails the same way until the user changes something.
      return .fail(ImportFailure(kind: .connectivity, message: detail, serverReached: false))
    case .localNetworkDenied:
      return .fail(ImportFailure(kind: .connectivity, serverReached: false))
    case .invalidRequest:
      return .fail(ImportFailure(kind: .preparation, serverReached: false))
    case .invalidResponse:
      return .fail(ImportFailure(kind: .unknownOutcome, serverReached: true))
    case .other(let detail):
      return .fail(ImportFailure(kind: .unknownOutcome, message: detail, serverReached: true))
    }
  }
}
