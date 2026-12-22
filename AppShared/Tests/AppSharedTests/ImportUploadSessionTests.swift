import Foundation
import Networking
import Testing
import os

@testable import AppShared

/// Answers the uploads of one test, told apart by the request's host.
private final class UploadStubProtocol: URLProtocol, @unchecked Sendable {
  enum Answer: Sendable {
    case status(Int, String)
    case error(URLError.Code)
    case hang
  }

  static let answers = OSAllocatedUnfairLock<[String: Answer]>(initialState: [:])

  override class func canInit(with _: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    guard let url = request.url, let host = url.host(),
      let answer = Self.answers.withLock({ $0[host] })
    else { return }
    switch answer {
    case .status(let status, let body):
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(body.utf8))
      client?.urlProtocolDidFinishLoading(self)
    case .error(let code):
      client?.urlProtocol(self, didFailWithError: URLError(code))
    case .hang:
      break
    }
  }
}

@Suite("Import upload session")
struct ImportUploadSessionTests {
  private let host = "\(UUID().uuidString.lowercased()).example.com"
  private let importID = UUID()
  private let session = ImportUploadSession(
    identityName: { _ in nil },
    makeSession: { delegate in
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [UploadStubProtocol.self]
      return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    })

  private func start(_ answer: UploadStubProtocol.Answer) async throws {
    UploadStubProtocol.answers.withLock { $0[host] = answer }
    let body = FileManager.default.temporaryDirectory
      .appendingPathComponent("ImportUploadSessionTests-\(UUID().uuidString)")
    try Data("body".utf8).write(to: body)
    var request = URLRequest(url: URL(string: "https://\(host)/")!)
    request.httpMethod = "POST"
    await session.start(importID: importID, serverID: UUID(), request: request, body: body)
  }

  @Test("The outcome is the server's task, and is given out once")
  func success() async throws {
    let task = UUID()
    try await start(.status(200, "\"\(task)\""))

    #expect(try await session.outcome(of: importID) { _, _ in } == task)
    #expect(await session.importIDs().isEmpty)
    await #expect(throws: ImportTransferInterrupted.self) {
      try await session.outcome(of: importID) { _, _ in }
    }
  }

  @Test("An error answer is the request error the direct upload throws")
  func httpError() async throws {
    try await start(.status(401, "{\"detail\": \"Invalid token\"}"))

    await #expect(throws: RequestError.unauthorized(detail: "Invalid token")) {
      try await session.outcome(of: importID) { _, _ in }
    }
  }

  @Test("A task the system cancelled is interrupted; another failure is not")
  func failures() async throws {
    try await start(.error(.cancelled))
    await #expect(throws: ImportTransferInterrupted.self) {
      try await session.outcome(of: importID) { _, _ in }
    }

    try await start(.error(.networkConnectionLost))
    await #expect(throws: RequestError.self) {
      try await session.outcome(of: importID) { _, _ in }
    }
  }

  @Test("Cancelling the wait keeps the upload; cancelling the upload ends the wait")
  func cancellation() async throws {
    try await start(.hang)
    let session = session
    let importID = importID

    let detached = Task { try await session.outcome(of: importID) { _, _ in } }
    try await Task.sleep(for: .milliseconds(50))
    detached.cancel()
    await #expect(throws: CancellationError.self) { try await detached.value }
    #expect(await session.importIDs() == [importID])

    let waiting = Task { try await session.outcome(of: importID) { _, _ in } }
    try await Task.sleep(for: .milliseconds(50))
    await session.cancel(importID: importID)
    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(await session.importIDs().isEmpty)
  }

  @Test("The task's description names import and server")
  func transferID() {
    let id = ImportUploadSession.TransferID(importID: UUID(), serverID: UUID())
    #expect(ImportUploadSession.TransferID(id.description) == id)
    #expect(ImportUploadSession.TransferID("1/2") == nil)
    #expect(ImportUploadSession.TransferID(nil) == nil)
  }
}
