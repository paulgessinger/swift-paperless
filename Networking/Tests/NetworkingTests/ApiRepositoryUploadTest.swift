//
//  ApiRepositoryUploadTest.swift
//  Networking
//

import Common
import DataModel
import Foundation
import Testing

@testable import Networking

// Own URLProtocol with its own state, so this suite can't race others.
final class UploadMockURLProtocol: URLProtocol, @unchecked Sendable {
  struct State {
    var requests: [URLRequest] = []
    var bodies: [Data] = []
    var response: (Int, String) = (200, "{}")
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var _state = State()

  static var state: State {
    get { lock.withLock { _state } }
    set { lock.withLock { _state = newValue } }
  }

  static func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [UploadMockURLProtocol.self]
    return URLSession(configuration: config)
  }

  override class func canInit(with _: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    var body = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var buffer = [UInt8](repeating: 0, count: 4096)
      while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
        body.append(buffer, count: count)
      }
    }
    let (status, text) = Self.lock.withLock {
      Self._state.requests.append(request)
      Self._state.bodies.append(body)
      return Self._state.response
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: status, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(text.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

@MainActor
@Suite(.serialized)
struct ApiRepositoryUploadTest {
  typealias Mock = UploadMockURLProtocol

  init() { Mock.state = Mock.State() }

  static func makeRepo(apiVersion: UInt = 9) -> ApiRepository {
    ApiRepository(
      connection: Connection(
        url: URL(string: "https://example.com")!, token: "t", identityName: nil),
      mode: .release, contentStore: nil, urlSession: Mock.makeSession(),
      apiVersion: apiVersion, backendVersion: Version(2, 20, 0))
  }

  static func file(_ bytes: Data, name: String = "scan.pdf") throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("upload-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try bytes.write(to: url)
    return url
  }

  @Test("The request for another session carries the same body, written to the given file")
  func uploadRequest() async throws {
    let file = try Self.file(Data("%PDF".utf8))
    let body = file.deletingLastPathComponent().appendingPathComponent("body.multipart")
    try Data("stale".utf8).write(to: body)

    let request = try #require(
      try await Self.makeRepo().uploadRequest(
        document: ProtoDocument(title: "Invoice"), file: file, filename: "in.pdf", body: body))

    #expect(Mock.state.requests.isEmpty)
    #expect(request.httpMethod == "POST")
    #expect(request.url?.path == "/api/documents/post_document")
    #expect(request.value(forHTTPHeaderField: "Authorization") != nil)
    let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
    let boundary = try #require(contentType.components(separatedBy: "boundary=").last)
    let text = String(decoding: try Data(contentsOf: body), as: UTF8.self)
    #expect(text.hasPrefix("--\(boundary)"))
    #expect(text.contains("Invoice"))
    #expect(text.contains("%PDF"))
    #expect(!text.contains("stale"))
  }

  @Test("An upload posts the fields and the exact file bytes, and returns the task id")
  func upload() async throws {
    let task = UUID()
    Mock.state.response = (200, "\"\(task.uuidString.lowercased())\"")
    let bytes = Data([0x25, 0x50, 0x44, 0x46, 0x0D, 0x0A, 0x00, 0xFF])
    let document = ProtoDocument(
      title: "Invoice", asn: 7, correspondent: 3, tags: [1, 2], created: nil)

    let returned = try await Self.makeRepo().upload(
      document: document, file: try Self.file(bytes), filename: "in \"quotes\".pdf",
      progress: nil)

    #expect(returned == task)
    let request = try #require(Mock.state.requests.first)
    #expect(request.httpMethod == "POST")
    #expect(request.url?.path == "/api/documents/post_document")
    let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
    let boundary = try #require(contentType.components(separatedBy: "boundary=").last)

    let body = try #require(Mock.state.bodies.first)
    let text = String(decoding: body, as: UTF8.self)
    for (name, value) in [
      ("title", "Invoice"), ("correspondent", "3"), ("archive_serial_number", "7"),
      ("tags", "1"), ("tags", "2"),
    ] {
      #expect(
        text.contains(
          "name=\"\(name)\"\r\nContent-Type: text/plain\r\n\r\n\(value)\r\n--\(boundary)"))
    }
    #expect(
      text.contains(
        "name=\"document\"; filename=\"in %22quotes%22.pdf\"\r\nContent-Type: application/pdf"))
    // The part's octets, between the blank line and the closing delimiter.
    let header = try #require(body.range(of: Data("application/pdf\r\n\r\n".utf8)))
    let end = try #require(body.range(of: Data("\r\n--\(boundary)--".utf8)))
    #expect(body[header.upperBound..<end.lowerBound] == bytes)
    #expect(end.upperBound == body.endIndex)
  }

  @Test("A server that answers without a task id yields none")
  func uploadWithoutTaskID() async throws {
    Mock.state.response = (200, "\"OK\"")
    let returned = try await Self.makeRepo().upload(
      document: ProtoDocument(created: nil), file: try Self.file(Data([1])),
      filename: "a.pdf", progress: nil)
    #expect(returned == nil)
  }

  @Test("Error statuses are reported like those of any other request")
  func uploadErrors() async throws {
    let file = try Self.file(Data([1]))
    func attempt() async throws {
      _ = try await Self.makeRepo().upload(
        document: ProtoDocument(created: nil), file: file, filename: "a.docx", progress: nil)
    }

    Mock.state.response = (401, #"{"detail": "Invalid token"}"#)
    await #expect(throws: RequestError.unauthorized(detail: "Invalid token")) {
      try await attempt()
    }
    Mock.state.response = (400, #"{"detail": "File type not supported"}"#)
    await #expect(
      throws: RequestError.unexpectedStatusCode(
        code: .badRequest, detail: "File type not supported")
    ) {
      try await attempt()
    }
  }

  @Test("A task is looked up by its Celery id, in either list shape")
  func taskByUUID() async throws {
    let id = UUID()
    let lower = id.uuidString.lowercased()

    Mock.state.response = (
      200,
      """
      [{"id": 5, "task_id": "\(lower)", "task_file_name": "a.pdf", "type": "file",
        "status": "SUCCESS", "result": null, "acknowledged": true, "related_document": "12"}]
      """
    )
    let v9 = try #require(try await Self.makeRepo().task(uuid: id))
    #expect(v9.taskId == id)
    #expect(v9.status == .SUCCESS)
    let query = try #require(Mock.state.requests.last?.url?.query)
    #expect(query == "task_id=\(lower)")

    Mock.state.response = (200, #"{"count": 0, "next": null, "previous": null, "results": []}"#)
    #expect(try await Self.makeRepo(apiVersion: 10).task(uuid: id) == nil)
  }

  @Test("A document is looked up by its checksum")
  func documentByChecksum() async throws {
    Mock.state.response = (
      200, #"{"count": 1, "next": null, "previous": null, "results": [{"id": 44}]}"#
    )
    #expect(try await Self.makeRepo().documentID(checksum: "abc123") == 44)
    let query = try #require(Mock.state.requests.last?.url?.query)
    #expect(query.contains("checksum__iexact=abc123"))

    Mock.state.response = (200, #"{"count": 0, "next": null, "previous": null, "results": []}"#)
    #expect(try await Self.makeRepo().documentID(checksum: "abc123") == nil)
  }
}
