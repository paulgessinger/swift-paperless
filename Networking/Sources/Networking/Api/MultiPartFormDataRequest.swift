//
//  MultiPartFormDataRequest.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 12.03.23.
//

import Foundation
import UniformTypeIdentifiers

extension NSMutableData {
  fileprivate func append(_ string: String) {
    if let data = string.data(using: .utf8) {
      append(data)
    }
  }
}

enum MultiPartFormDataError: Error, LocalizedError {
  case notAFile(url: URL)
  case noMimeType

  var errorDescription: String? {
    switch self {
    case .notAFile:
      "Given input does not represent a file"
    case .noMimeType:
      "File type could not be determined"
    }
  }
}

struct MultiPartFormDataRequest {
  typealias Error = MultiPartFormDataError

  private let boundary: String = UUID().uuidString
  let body = NSMutableData()

  func add(name: String, string: String) {
    body.append("--\(boundary)\r\n")
    body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n")
    body.append("Content-Type: text/plain\r\n")
    body.append("\r\n")
    body.append(string)
    body.append("\r\n")
  }

  func add(name _: String, url: URL, mimeType: String? = nil, filename: String? = nil) throws {
    guard url.isFileURL else {
      throw Error.notAFile(url: url)
    }

    guard let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? mimeType
    else {
      throw Error.noMimeType
    }

    let data = try Data(contentsOf: url)

    let filename = filename ?? url.lastPathComponent

    body.append("--\(boundary)\r\n")
    body.append("Content-Disposition: form-data; name=\"document\"; filename=\"\(filename)\"\r\n")
    body.append("Content-Type: \(mimeType)\r\n")
    body.append("\r\n")
    body.append(data)
    body.append("\r\n")
  }

  func addTo(request: inout URLRequest) {
    // Each `add` call already terminates its part with the trailing CRLF
    // that RFC 2046 requires before the next boundary delimiter, so the
    // closing boundary must not prepend another one.
    body.append("--\(boundary)--")

    request.httpMethod = "POST"
    request.httpBody = body as Data
    request.setValue(
      "multipart/form-data; boundary=\(boundary)",
      forHTTPHeaderField: "Content-Type")
  }
}

/// A multipart body written to a file, so an upload of any size is streamed
/// from disk instead of held in memory.
struct MultiPartFormDataFile {
  private let boundary: String = UUID().uuidString
  private let handle: FileHandle

  /// Creates the file at `url`, replacing one that exists.
  init(url: URL) throws {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    handle = try FileHandle(forWritingTo: url)
  }

  func add(name: String, string: String) throws {
    try write("--\(boundary)\r\n")
    try write("Content-Disposition: form-data; name=\"\(name)\"\r\n")
    try write("Content-Type: text/plain\r\n\r\n")
    try write(string)
    try write("\r\n")
  }

  /// Appends the file's bytes as the part `name`. A type that cannot be told
  /// from the extension is sent as `application/octet-stream`; the server
  /// detects the type from the content.
  func add(name: String, file: URL, filename: String) throws {
    let mimeType =
      UTType(filenameExtension: (filename as NSString).pathExtension)?.preferredMIMEType
      ?? UTType(filenameExtension: file.pathExtension)?.preferredMIMEType
      ?? "application/octet-stream"
    // As browsers escape a filename in a form-data header.
    let escaped =
      filename
      .replacingOccurrences(of: "\"", with: "%22")
      .replacingOccurrences(of: "\r", with: "%0D")
      .replacingOccurrences(of: "\n", with: "%0A")
    try write("--\(boundary)\r\n")
    try write(
      "Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(escaped)\"\r\n")
    try write("Content-Type: \(mimeType)\r\n\r\n")
    let source = try FileHandle(forReadingFrom: file)
    defer { try? source.close() }
    while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty {
      try handle.write(contentsOf: chunk)
    }
    try write("\r\n")
  }

  /// Writes the closing boundary and closes the file.
  /// - Returns: the value for the request's `Content-Type` header.
  func finish() throws -> String {
    try write("--\(boundary)--")
    try handle.close()
    return "multipart/form-data; boundary=\(boundary)"
  }

  private func write(_ string: String) throws {
    try handle.write(contentsOf: Data(string.utf8))
  }
}
