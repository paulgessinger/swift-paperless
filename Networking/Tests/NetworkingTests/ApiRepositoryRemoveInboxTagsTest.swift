//
//  ApiRepositoryRemoveInboxTagsTest.swift
//  Networking
//

import Common
import DataModel
import Foundation
import Testing

@testable import Networking

// Own URLProtocol with its own state, so this suite can't race others.
final class InboxTagsMockURLProtocol: URLProtocol, @unchecked Sendable {
  struct State {
    var requests: [String] = []
    var patches: [String] = []
    /// Status and body per method.
    var get: (Int, String) = (404, "{}")
    var patch: (Int, String) = (404, "{}")
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var _state = State()

  static var state: State {
    get { lock.withLock { _state } }
    set { lock.withLock { _state = newValue } }
  }

  static func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [InboxTagsMockURLProtocol.self]
    return URLSession(configuration: config)
  }

  override class func canInit(with _: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let url = request.url!
    let method = request.httpMethod ?? "GET"
    var state = Self.state
    state.requests.append("\(method) \(url.path)")
    let (status, body): (Int, String)
    if url.path.contains("/tags") {
      (status, body) = (
        200,
        """
        {"count": 2, "next": null, "previous": null, "results": [
          \(Self.tag(1, inbox: true)), \(Self.tag(2, inbox: false))]}
        """
      )
    } else if method == "PATCH" {
      state.patches.append(String(decoding: Self.body(of: request), as: UTF8.self))
      (status, body) = state.patch
    } else {
      (status, body) = state.get
    }
    Self.state = state
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  /// URLProtocol sees the body as a stream.
  private static func body(of request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
      data.append(buffer, count: count)
    }
    return data
  }

  private static func tag(_ id: Int, inbox: Bool) -> String {
    """
    {"id": \(id), "slug": "t\(id)", "name": "t\(id)", "color": "#bde38f",
     "text_color": "#000000", "match": "", "matching_algorithm": 6,
     "is_insensitive": false, "is_inbox_tag": \(inbox), "document_count": 0,
     "owner": 2, "user_can_change": true}
    """
  }
}

@MainActor
@Suite(.serialized)
struct ApiRepositoryRemoveInboxTagsTest {
  typealias Mock = InboxTagsMockURLProtocol

  init() { Mock.state = Mock.State() }

  static func makeRepo(_ version: Version?) -> ApiRepository {
    ApiRepository(
      connection: Connection(
        url: URL(string: "https://example.com")!, token: "t", identityName: nil),
      mode: .release, contentStore: nil, urlSession: Mock.makeSession(),
      apiVersion: 4, backendVersion: version)
  }

  static func document(tags: [UInt]) -> String {
    """
    {"id": 10, "title": "t", "created": "2024-01-01", "tags": \(tags), "owner": 2}
    """
  }

  @Test("From 2.5.0, one PATCH with only the flag")
  func flag() async throws {
    Mock.state.patch = (200, Self.document(tags: [2, 3]))

    let updated = try await Self.makeRepo(Version(2, 5, 0)).removeInboxTags(documentID: 10)

    #expect(updated.tags == [2, 3])
    #expect(Mock.state.requests == ["PATCH /api/documents/10"])
    #expect(Mock.state.patches == [#"{"remove_inbox_tags":true}"#])
  }

  @Test(
    "Before 2.5.0 and on an unknown version, a PATCH with only the server's remaining tags",
    arguments: [Version(2, 4, 3), nil])
  func fallback(version: Version?) async throws {
    Mock.state.get = (200, Self.document(tags: [3, 1, 2]))
    Mock.state.patch = (200, Self.document(tags: [3, 2]))

    let updated = try await Self.makeRepo(version).removeInboxTags(documentID: 10)

    #expect(updated.tags == [3, 2])
    #expect(
      Mock.state.requests == [
        "GET /api/tags", "GET /api/documents/10", "PATCH /api/documents/10",
      ])
    #expect(Mock.state.patches == [#"{"tags":[3,2]}"#])
  }

  @Test("The fallback does not PATCH a document without inbox tags")
  func fallbackNothingToRemove() async throws {
    Mock.state.get = (200, Self.document(tags: [3, 2]))

    let updated = try await Self.makeRepo(Version(2, 4, 3)).removeInboxTags(documentID: 10)

    #expect(updated.tags == [3, 2])
    #expect(Mock.state.patches.isEmpty)
  }

  @Test("The fallback does not PATCH when the fetch fails", arguments: [404, 500])
  func fallbackFetchFails(status: Int) async throws {
    Mock.state.get = (status, "{}")

    await #expect(throws: RequestError.self) {
      try await Self.makeRepo(Version(2, 4, 3)).removeInboxTags(documentID: 10)
    }
    #expect(Mock.state.patches.isEmpty)
  }

  // MARK: - Together with an edit

  private static func edited(tags: [UInt]) -> Document {
    Document(id: 10, title: "edited", created: .now, tags: tags)
  }

  @Test("From 2.5.0, an edit carries the flag and no tags it didn't change")
  func editWithFlag() async throws {
    Mock.state.patch = (200, Self.document(tags: [2, 3]))

    let updated = try await Self.makeRepo(Version(2, 5, 0)).update(
      document: Self.edited(tags: [1, 2]), changing: [.title], removingInboxTags: true)

    #expect(updated.tags == [2, 3])
    #expect(Mock.state.requests == ["PATCH /api/documents/10"])
    #expect(try Self.patch() == ["title": "edited", "remove_inbox_tags": true])
  }

  @Test("An edit leaves the inbox tags alone unless asked to remove them")
  func editWithoutFlag() async throws {
    Mock.state.patch = (200, Self.document(tags: [1, 2]))

    _ = try await Self.makeRepo(Version(2, 5, 0)).update(
      document: Self.edited(tags: [1, 2]), changing: [.title], removingInboxTags: false)

    #expect(try Self.patch() == ["title": "edited"])
  }

  @Test("Before 2.5.0, an edit carries the server's remaining tags")
  func editFallback() async throws {
    Mock.state.get = (200, Self.document(tags: [3, 1, 2]))
    Mock.state.patch = (200, Self.document(tags: [3, 2]))

    _ = try await Self.makeRepo(Version(2, 4, 3)).update(
      document: Self.edited(tags: [1, 2]), changing: [.title], removingInboxTags: true)

    #expect(try Self.patch() == ["title": "edited", "tags": [3, 2]])
  }

  @Test("Before 2.5.0, edited tags are sent without the inbox tags")
  func editFallbackChangedTags() async throws {
    Mock.state.patch = (200, Self.document(tags: [2, 4]))

    _ = try await Self.makeRepo(Version(2, 4, 3)).update(
      document: Self.edited(tags: [1, 2, 4]), changing: [.tags], removingInboxTags: true)

    #expect(Mock.state.requests == ["GET /api/tags", "PATCH /api/documents/10"])
    #expect(try Self.patch() == ["tags": [2, 4]])
  }

  /// The only PATCH sent, as an object, since its key order varies.
  private static func patch() throws -> NSDictionary {
    try #require(Mock.state.patches.count == 1)
    let object = try JSONSerialization.jsonObject(with: Data(Mock.state.patches[0].utf8))
    return try #require(object as? NSDictionary)
  }
}
