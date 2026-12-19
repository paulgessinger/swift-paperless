//
//  ApiRepository.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 18.02.23.
//

import Common
import DataModel
import Foundation
import Semaphore
import SwiftUI
import os

public struct DecodingErrorWithRootType: Error {
  public let type: any Any.Type
  public let error: DecodingError
}

@MainActor
public class ApiRepository {
  public nonisolated
    let connection: Connection

  public enum Mode: Sendable {
    case release
    case debug
  }

  nonisolated
    let mode: Mode

  private let urlSession: URLSession
  private let urlSessionDelegate: PaperlessURLSessionDelegate
  private let thumbnailSessionDelegate: PaperlessURLSessionDelegate
  private let contentStore: ContentStore?
  /// The index the store's files are recorded in. Without it (or without the
  /// store) downloads go to a temporary file and nothing is cached.
  private let fileIndex: (any FileIndex)?

  // Per-key in-flight task map: two concurrent downloads of the same blob
  // share one network request rather than racing into the ContentStore.
  //
  // Keyed by the staleness stamp as well as the content key. Coalescing on the
  // content key alone would merge callers holding the same version but
  // different `modified` timestamps, and whichever won the race would record
  // its own stamp in the index for both — recording the blob as fresher than
  // it is if the loser held the newer stamp, which the freshness lookup would
  // then happily serve.
  private struct DownloadKey: Hashable {
    let content: ContentStore.Key
    let modified: Date
  }

  // Every joined caller is fed progress by the shared operation, not just the
  // one that started it: a second view opening the same document used to show
  // a bar frozen at zero for the whole download.
  private let inFlightDownloads = SingleFlight<DownloadKey, URL>()

  // Detected API/backend versions. Mutable because detection can be re-run at
  // runtime: if the backend is unreachable at init we lock in the minimum API
  // version, and a later 406 (`unsupportedVersion`) triggers a re-probe so the
  // repository recovers once the backend comes back online.
  private var apiVersion: UInt?
  nonisolated
    public static let minimumApiVersion: UInt = 3
  nonisolated
    public static let minimumVersion = Version(1, 14, 1)
  nonisolated
    public static let maximumApiVersion: UInt = 10
  private var backendVersion: Version?

  // Single-flight guard for runtime re-probing: when several in-flight requests
  // 406 at once (e.g. the backend just came back online) they share one probe
  // rather than each hammering the backend through the full version sweep.
  private var versionReprobeTask: Task<UInt?, Never>?

  public var effectiveApiVersion: UInt {
    // If X-Api-Version can't be read (e.g. 401 before middleware), apiVersion is nil.
    // Defaulting to minimumApiVersion ensures compatibility and lets the app handle real 401s for user recovery.
    min(Self.maximumApiVersion, apiVersion ?? Self.minimumApiVersion)
  }

  /// Called whenever a probe learns versions that differ from the current
  /// ones, so the caller can persist them for the next
  /// ``init(connection:mode:contentStore:fileIndex:knownVersions:onVersionsChange:)``.
  private let onVersionsChange: (@MainActor (BackendVersions) -> Void)?

  /// Both versions, once a probe (or the caller's `knownVersions`) has supplied them.
  public var versions: BackendVersions? {
    guard let apiVersion, let backendVersion else { return nil }
    return BackendVersions(apiVersion: apiVersion, backendVersion: backendVersion)
  }

  // Test seam: skips the backend-version discovery network call and accepts
  // a caller-provided URLSession (typically backed by `MockURLProtocol`).
  init(
    connection: Connection, mode: Mode, contentStore: ContentStore?,
    fileIndex: (any FileIndex)? = nil,
    urlSession: URLSession, apiVersion: UInt? = nil,
    backendVersion: Version? = nil,
    onVersionsChange: (@MainActor (BackendVersions) -> Void)? = nil
  ) {
    self.connection = connection
    self.mode = mode
    self.contentStore = contentStore
    self.fileIndex = fileIndex
    let delegate = PaperlessURLSessionDelegate(identityName: connection.identity)
    urlSessionDelegate = delegate
    thumbnailSessionDelegate = Self.makeThumbnailSessionDelegate(from: delegate)
    self.urlSession = urlSession
    self.apiVersion = apiVersion
    self.backendVersion = backendVersion
    self.onVersionsChange = onVersionsChange
  }

  /// - Parameters:
  ///   - contentStore: where downloaded files are kept, shared by every server.
  ///   - fileIndex: the index those files are recorded in. Both or neither:
  ///     a store without an index would hold files nothing can account for.
  ///   - knownVersions: with these, the repository is usable immediately and
  ///     re-probes in the background; without, it probes before returning.
  public init(
    connection: Connection, mode: Mode, contentStore: ContentStore?, fileIndex: (any FileIndex)?,
    knownVersions: BackendVersions? = nil,
    onVersionsChange: (@MainActor (BackendVersions) -> Void)? = nil
  ) async {
    self.connection = connection
    self.mode = mode
    self.contentStore = contentStore
    self.fileIndex = fileIndex
    self.onVersionsChange = onVersionsChange
    let sanitizedUrl = Self.sanitizeUrlForLog(connection.url)
    let tokenStr = sanitize(token: connection.token)
    Logger.networking.notice(
      "Initializing ApiRepository with connection \(sanitizedUrl, privacy: .public) and token \(tokenStr, privacy: .public)"
    )

    let delegate = PaperlessURLSessionDelegate(identityName: connection.identity)

    urlSessionDelegate = delegate
    thumbnailSessionDelegate = Self.makeThumbnailSessionDelegate(from: delegate)
    urlSession = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)

    if let knownVersions {
      // Serve from the last-known versions right away; the server's answer
      // lands whenever it does, and a 406 in the meantime re-probes anyway.
      apiVersion = knownVersions.apiVersion
      backendVersion = knownVersions.backendVersion
      Logger.networking.notice(
        "Using known backend versions: API version: \(knownVersions.apiVersion), backend version: \(knownVersions.backendVersion)"
      )
      Task { _ = await self.reprobeVersion() }
      return
    }

    let probe = await Self.loadBackendVersions(urlSession: urlSession, connection: connection)
    if case .found(let versions) = probe {
      adopt(apiVersion: versions.apiVersion, backendVersion: versions.backendVersion)
    } else if case .noHeaders = probe,
      let detected = await Self.iterateAcceptedApiVersion(
        urlSession: urlSession, connection: connection)
    {
      // Header probe failed; tried Accept versions until backend responded. No backend version string learned; feature support is conservative until successful header probe.
      apiVersion = detected
      backendVersion = nil
      Logger.networking.notice(
        "Header probe failed; iteration probe selected API version \(detected)")
    } else {
      apiVersion = nil
      backendVersion = nil
    }

    if let apiVersion, let backendVersion {
      Logger.networking.notice(
        "Backend version info: API version: \(apiVersion), backend version: \(backendVersion)")

      if apiVersion < Self.minimumApiVersion || Self.maximumApiVersion < apiVersion {
        let minimumApiVersion = Self.minimumApiVersion
        let maximumApiVersion = Self.maximumApiVersion
        Logger.networking.info(
          "Backend API version \(apiVersion) is outside of tested range of API versions [\(minimumApiVersion), \(maximumApiVersion)]"
        )
      }

    } else {
      Logger.networking.warning("Did not get backend version info")
    }
  }

  /// A *separate* delegate from the API session's: same client-certificate
  /// credential, but it also records every task's wire bytes as `.thumbnails`.
  /// The image pipeline is the only session it is attached to, and everything
  /// that session loads is a thumbnail (prefetch, cells, previews), so the
  /// category is fixed rather than read from a task-local, which a delegate
  /// callback couldn't see anyway.
  ///
  /// The API session keeps the non-recording delegate: its requests are counted
  /// by their per-task delegate, in `fetchData` and in the document download
  /// paths, so a session-level recorder there would count them twice.
  public nonisolated
    var imageSessionDelegate: (any URLSessionDelegate)?
  {
    thumbnailSessionDelegate
  }

  /// Document file downloads are filed under `.documents` regardless of the
  /// caller's task-local category: the metrics callback runs outside the
  /// caller's task, and a file download is the same kind of traffic whichever
  /// screen asked for it.
  nonisolated static func recordDocumentTransfer(sent: Int64, received: Int64) {
    NetworkTransfer.record(bytes: Int(sent + received), category: .documents)
  }

  private nonisolated static func makeThumbnailSessionDelegate(
    from delegate: PaperlessURLSessionDelegate
  ) -> PaperlessURLSessionDelegate {
    delegate.recordingTransfers { sent, received in
      NetworkTransfer.record(bytes: Int(sent + received), category: .thumbnails)
    }
  }

  private nonisolated
    var apiToken: String?
  {
    connection.token
  }

  public nonisolated
    func url(_ endpoint: Endpoint) throws -> URL
  {
    let connection = connection
    Logger.networking.trace("Making API endpoint URL with \(connection.url) for \(endpoint.path)")
    guard let url = endpoint.url(url: connection.url) else {
      let sanitizedUrl = Self.sanitizeUrlForLog(connection.url)
      Logger.networking.error("Unable to make URL: \(sanitizedUrl, privacy: .public)")
      throw RequestError.invalidRequest
    }
    return url
  }

  let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  public func request(url: URL) -> URLRequest {
    let sanitizedUrl = Self.sanitizeUrlForLog(url)
    var request = URLRequest(url: url)
    addTokenTo(request: &request)
    request.setValue(
      "application/json; version=\(effectiveApiVersion)", forHTTPHeaderField: "Accept")
    connection.extraHeaders.apply(toRequest: &request)
    let headerStr = sanitize(headers: request.allHTTPHeaderFields)
    Logger.networking.info(
      "Creating API request for URL \(sanitizedUrl, privacy: .public), headers: \(headerStr, privacy: .public)"
    )
    return request
  }

  public func request(_ endpoint: Endpoint) throws -> URLRequest {
    try request(url: url(endpoint))
  }

  private nonisolated
    static func sanitizeUrlForLog(_ url: URL) -> String
  {
    #if DEBUG
      return url.absoluteString
    #else
      guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        Logger.networking.error("sanitizeUrlForLog failed")
        return "<private>"
      }

      components.host = "example.com"
      guard let result = components.url else {
        Logger.networking.error("sanitizeUrlForLog failed")
        return "<private>"
      }

      return result.absoluteString
    #endif
  }

  private nonisolated static func sentApiVersion(in request: URLRequest) -> UInt? {
    guard let accept = request.value(forHTTPHeaderField: "Accept"),
      let match = try? /version=(\d+)/.firstMatch(in: accept)
    else {
      return nil
    }
    return UInt(match.1)
  }

  static func sanitizedError(_ error: some Error, url: URL) -> String {
    #if DEBUG
      return String(describing: error)
    #else
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let scheme = components?.scheme ?? "http"
      return String(describing: error).replacingOccurrences(
        of: url.absoluteString, with: "\(scheme)://example.com")
    #endif
  }

  func fetchData(
    for request: URLRequest, expectedStatus: HTTPStatusCode = .ok,
    progress: (@Sendable (Double) -> Void)? = nil,
    cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalCacheData
  ) async throws -> (Data, URLResponse) {
    do {
      return try await Self.fetchData(
        for: request, expectedStatus: expectedStatus, progress: progress, cachePolicy: cachePolicy,
        urlSession: urlSession
      )
    } catch RequestError.unsupportedVersion(let sentVersion) {
      // The backend rejected our API version. This is the recovery path for a
      // version that was locked in against an unreachable backend (app launched
      // offline → minimum API version). Re-probe the live backend; if a
      // different version comes back, retry the request once with a corrected
      // Accept header. The retried call goes straight to the static helper, so a
      // second 406 propagates instead of looping.
      Logger.networking.warning(
        "Request rejected as unsupported API version (sent \(String(describing: sentVersion), privacy: .public))"
      )

      // Retries the original request once with `version`, bypassing this
      // recovery path so a second 406 propagates instead of looping.
      func retry(withVersion version: UInt) async throws -> (Data, URLResponse) {
        var retry = request
        retry.setValue(
          "application/json; version=\(version)", forHTTPHeaderField: "Accept")
        return try await Self.fetchData(
          for: retry, expectedStatus: expectedStatus, progress: progress,
          cachePolicy: cachePolicy, urlSession: urlSession
        )
      }

      // The effective version may have moved on while this request was in
      // flight: a concurrent request 406'd first, re-probed, and learned the
      // real version. This request was sent with the stale version, so its 406
      // says nothing new about the backend — retry with the version we now
      // hold rather than probing again. Without this, requests that 406 after
      // a probe has already completed each kick off a redundant probe.
      if let sentVersion, sentVersion != effectiveApiVersion {
        let currentVersion = effectiveApiVersion
        Logger.networking.notice(
          "API version already moved from \(sentVersion) to \(currentVersion) since the request was sent; retrying without re-probing"
        )
        return try await retry(withVersion: currentVersion)
      }

      Logger.networking.notice("Re-probing backend for its API version")
      guard await reprobeVersion() != nil else {
        Logger.networking.error(
          "Re-probe failed to detect a working API version; propagating unsupportedVersion")
        throw RequestError.unsupportedVersion(sentVersion: sentVersion)
      }

      let retryVersion = effectiveApiVersion
      guard retryVersion != sentVersion else {
        Logger.networking.error(
          "Re-probe yielded the same API version (\(retryVersion)); propagating unsupportedVersion to avoid a retry loop"
        )
        throw RequestError.unsupportedVersion(sentVersion: sentVersion)
      }

      Logger.networking.notice(
        "Re-probe selected API version \(retryVersion); retrying request once")
      return try await retry(withVersion: retryVersion)
    }
  }

  /// Set the versions and report them through `onVersionsChange` if they differ.
  private func adopt(apiVersion: UInt, backendVersion: Version?) {
    let before = versions
    self.apiVersion = apiVersion
    self.backendVersion = backendVersion
    if let after = versions, after != before {
      onVersionsChange?(after)
    }
  }

  // Re-runs API-version detection: in the background after starting from known
  // versions, and after the backend rejected a request with 406
  // (`unsupportedVersion`) — typically because the version was locked in while
  // the backend was unreachable. Updates `apiVersion`/`backendVersion` in place
  // and returns the detected API version, or nil if detection failed (e.g. the
  // backend is still unreachable). Concurrent callers share one in-flight probe.
  func reprobeVersion() async -> UInt? {
    if let versionReprobeTask {
      return await versionReprobeTask.value
    }

    let task = Task<UInt?, Never> {
      let probe = await Self.loadBackendVersions(urlSession: urlSession, connection: connection)
      switch probe {
      case .found(let versions):
        adopt(apiVersion: versions.apiVersion, backendVersion: versions.backendVersion)
        return versions.apiVersion
      case .unreachable:
        return nil
      case .noHeaders:
        break
      }
      if let detected = await Self.iterateAcceptedApiVersion(
        urlSession: urlSession, connection: connection)
      {
        // The iteration probe can't learn the backend version string; keep any
        // previously-known value rather than clobbering feature support to nil.
        adopt(apiVersion: detected, backendVersion: backendVersion)
        return detected
      }
      return nil
    }

    // Publish the task before the first suspension point. `reprobeVersion` is
    // MainActor-isolated and `Task { }` doesn't suspend, so there is no
    // check-then-act window between the lookup above and this store: a
    // concurrent caller observes either "no probe yet" or this exact task.
    versionReprobeTask = task
    defer {
      if versionReprobeTask == task {
        versionReprobeTask = nil
      }
    }
    return await task.value
  }

  /// Whether a request that failed with `error` is retried once: only reads,
  /// since a write that timed out may already have been applied, and only for
  /// a connection that stalled or dropped mid-flight.
  nonisolated static func retriesOnce(_ request: URLRequest, after error: URLError) -> Bool {
    let method = request.httpMethod ?? "GET"
    guard method == "GET" || method == "HEAD" else { return false }
    return error.code == .timedOut || error.code == .networkConnectionLost
  }

  private static func fetchData(
    for request: URLRequest, expectedStatus: HTTPStatusCode = .ok,
    progress: (@Sendable (Double) -> Void)? = nil,
    cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalCacheData,
    urlSession: URLSession
  ) async throws -> (Data, URLResponse) {
    var request = request

    guard let url = request.url else {
      Logger.networking.error("Request URL is nil")
      throw RequestError.invalidRequest
    }

    let sanitizedUrl = Self.sanitizeUrlForLog(url)
    Logger.networking.info(
      "Fetching request data for \(request.httpMethod ?? "??", privacy: .public) \(sanitizedUrl, privacy: .public)"
    )

    let cachePolicyName =
      switch cachePolicy {
      case .useProtocolCachePolicy:
        "useProtocolCachePolicy"
      case .reloadIgnoringLocalCacheData:
        "reloadIgnoringLocalCacheData"
      case .reloadIgnoringLocalAndRemoteCacheData:
        "reloadIgnoringLocalAndRemoteCacheData"
      case .returnCacheDataElseLoad:
        "returnCacheDataElseLoad"
      case .returnCacheDataDontLoad:
        "returnCacheDataDontLoad"
      case .reloadRevalidatingCacheData:
        "reloadRevalidatingCacheData"
      @unknown default:
        "unknown"
      }

    Logger.networking.debug(
      "Using cache policy \(cachePolicyName, privacy: .public) for request \(sanitizedUrl, privacy: .public)"
    )
    request.cachePolicy = cachePolicy

    // Captured *here*, while still inside the caller's task-local scope. The
    // metrics callback below fires on a URLSession delegate queue, outside this
    // task, where `NetworkTransfer.category` reads its `.other` default — which
    // silently collapsed the whole breakdown into "Other".
    let transferCategory = NetworkTransfer.category

    func load() async throws -> (Data, URLResponse) {
      try await urlSession.getData(for: request, progress: progress) { sent, received in
        // Best-effort data-transfer accounting. Wire bytes from the task
        // metrics, not `data.count`: the API gzips well, so the decoded length
        // overstated actual traffic several-fold, and a `URLCache` hit counted
        // as if it had been fetched.
        NetworkTransfer.record(bytes: Int(sent + received), category: transferCategory)
      }
    }

    let result: (Data, URLResponse)
    do {
      do {
        result = try await load()
      } catch let error as URLError where Self.retriesOnce(request, after: error) {
        // Typically a pooled connection that died while the device slept (or a
        // VPN re-established its path); a second attempt opens a fresh one.
        Logger.networking.notice(
          "Retrying \(request.httpMethod ?? "GET", privacy: .public) \(sanitizedUrl, privacy: .public) once after \(error.code.rawValue)"
        )
        result = try await load()
      }
    } catch let error where error.isCancellationError {
      Logger.networking.info(
        "Fetch request task for \(request.httpMethod ?? "??", privacy: .public) \(sanitizedUrl, privacy: .public) was cancelled"
      )
      throw error
    } catch {
      let sanitizedError = sanitizedError(error, url: url)
      Logger.networking.error(
        "Caught error fetching \(sanitizedUrl, privacy: .public): \(sanitizedError, privacy: .public)"
      )
      // Classified here, where it failed, so the path status is the one the
      // request actually saw.
      throw RequestError.normalizingTransportFailure(error, path: NetworkPathProbe.sample())
    }

    let (data, response) = result

    Logger.networking.trace("Checking response of url \(sanitizedUrl, privacy: .public)")

    guard let response = response as? HTTPURLResponse, let status = response.status else {
      let body = String(data: data, encoding: .utf8) ?? "[NO BODY]"
      Logger.networking.error(
        "Response to \(sanitizedUrl, privacy: .public) is not HTTPURLResponse, body: \(body, privacy: .public)"
      )
      throw RequestError.invalidResponse
    }

    if status != expectedStatus {
      let body = String(data: data, encoding: .utf8) ?? "[NO BODY]"
      Logger.networking.error(
        "URLResponse to \(request.httpMethod ?? "???", privacy: .public) \(sanitizedUrl, privacy: .public) has status code \(response.statusCode) != \(expectedStatus), body: \(body, privacy: .public)"
      )

      switch status {
      case .forbidden:
        throw RequestError.forbidden(body: data)
      case .unauthorized:
        throw RequestError.unauthorized(body: data)
      case .notAcceptable:
        throw RequestError.unsupportedVersion(sentVersion: sentApiVersion(in: request))
      default:
        throw RequestError.unexpectedStatusCode(code: status, body: data)
      }
    }

    Logger.networking.trace(
      "URLResponse for \(sanitizedUrl, privacy: .public) has status code \(expectedStatus) as expected"
    )

    return (data, response)
  }

  @concurrent
  private nonisolated static func decodeBackground<T: Decodable & Sendable>(
    _ type: T.Type, from data: Data
  ) async throws -> T {
    try decoder.decode(type, from: data)
  }

  func fetchData<T: Decodable & Sendable>(
    for request: URLRequest, as type: T.Type,
    expectedStatus: HTTPStatusCode = .ok,
    progress: (@Sendable (Double) -> Void)? = nil,
    cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalCacheData
  ) async throws -> T {
    let (data, _) = try await fetchData(
      for: request, expectedStatus: expectedStatus, progress: progress, cachePolicy: cachePolicy)
    do {
      return try await Self.decodeBackground(type, from: data)
    } catch let error as DecodingError {
      let sanitizedUrl =
        request.url.map(Self.sanitizeUrlForLog) ?? "<unknown>"
      let body = String(data: data, encoding: .utf8) ?? "[NO BODY]"
      if mode == .release {
        Logger.networking.error(
          "Unable to decode response to \(sanitizedUrl, privacy: .public) as \(T.self, privacy: .public) from body \(body, privacy: .private): \(error)"
        )
      } else {
        let desc =
          "\(error.localizedDescription), \(error.errorDescription ?? "No error description")"
        Logger.networking.error(
          "Unable to decode response to \(sanitizedUrl, privacy: .public) as \(T.self, privacy: .public) from body \(body, privacy: .public): \(error) \(desc, privacy: .public)"
        )

        switch error {
        case .typeMismatch(let type, let context):
          Logger.networking.error(
            "-> Type mismatch: \(type.self, privacy: .public) \(context.debugDescription, privacy: .public)"
          )
        case .valueNotFound(let type, let context):
          Logger.networking.error(
            "-> Value not found: \(type.self, privacy: .public) \(context.debugDescription, privacy: .public)"
          )
        case .keyNotFound(let key, let context):
          Logger.networking.error(
            "-> Key not found: \(key.debugDescription, privacy: .public) \(context.debugDescription, privacy: .public)"
          )
        case .dataCorrupted(let context):
          Logger.networking.error(
            "-> Data corrupted: \(type.self, privacy: .public) \(context.debugDescription, privacy: .public)"
          )
        default:
          Logger.networking.error("-> Unknown decoding error")
        }
      }
      throw DecodingErrorWithRootType(type: T.self, error: error)
    }
  }

}

extension ApiRepository: Repository {
  public func update(
    document: Document, changing fields: Set<WritableDocumentField>, removingInboxTags: Bool
  ) async throws -> Document {
    // Request full_perms so the PATCH response carries permissions/custom fields:
    // the cache writes the result at `.full`, which replaces the row outright, so
    // a permission-less response would otherwise drop them.
    let endpoint = Endpoint.document(id: document.id, fullPerms: true)
    var element = ApiDocumentUpdate(from: document, changing: fields)
    if removingInboxTags {
      if supports(feature: .removeInboxTags) {
        element.remove_inbox_tags = true
      } else {
        let inboxTags = try await inboxTagIDs()
        let current =
          if let tags = element.tags { tags } else {
            try await send(endpoint: endpoint, returns: ApiDocument.self).tags
          }
        let remaining = current.filter { !inboxTags.contains($0) }
        if remaining != current { element.tags = remaining }
      }
    }
    return try await update(element: element, endpoint: endpoint, returns: ApiDocument.self).domain
  }

  private func inboxTagIDs() async throws -> Set<UInt> {
    Set(try await tags().filter(\.isInboxTag).map(\.id))
  }

  public func removeInboxTags(documentID: UInt) async throws -> Document {
    // `full_perms` for the cache write, as in `update(document:changing:removingInboxTags:)`.
    let endpoint = Endpoint.document(id: documentID, fullPerms: true)
    if supports(feature: .removeInboxTags) {
      return try await update(
        element: ApiDocumentUpdate(remove_inbox_tags: true), endpoint: endpoint,
        returns: ApiDocument.self
      ).domain
    }

    let inboxTags = try await inboxTagIDs()
    let current = try await send(endpoint: endpoint, returns: ApiDocument.self)
    let remaining = current.tags.filter { !inboxTags.contains($0) }
    guard remaining != current.tags else { return current.domain }
    return try await update(
      element: ApiDocumentTagsUpdate(tags: remaining), endpoint: endpoint,
      returns: ApiDocument.self
    ).domain
  }

  /// The text parts of a `post_document` request, in the order they are sent.
  private func createFields(for document: ProtoDocument) throws -> [(name: String, value: String)] {
    var fields: [(name: String, value: String)] = []
    if !document.title.isEmpty {
      fields.append(("title", document.title))
    }

    if let corr = document.correspondent {
      fields.append(("correspondent", String(corr)))
    }

    if let created = document.created {
      let formatter = DateFormatter()
      formatter.dateFormat = "yyyy-MM-dd"
      fields.append(("created", formatter.string(from: created)))
    }

    if let dt = document.documentType {
      fields.append(("document_type", String(dt)))
    }

    if let storagePath = document.storagePath {
      fields.append(("storage_path", String(storagePath)))
    }

    if let asn = document.asn {
      fields.append(("archive_serial_number", String(asn)))
    }

    for tag in document.tags {
      fields.append(("tags", String(tag)))
    }

    if supports(feature: .customFieldsOnCreate), !document.customFields.isEmpty {
      Logger.networking.debug("Adding custom fields to document create request")

      let encoded = try document.customFields.encodeToDictionary(encoder: encoder)
      if let encodedStr = String(data: encoded, encoding: .utf8) {
        fields.append(("custom_fields", encodedStr))
      } else {
        Logger.networking.error("Failed to encode custom fields to JSON")
      }
    }
    return fields
  }

  public func create(document: ProtoDocument, file: URL, filename: String) async throws {
    Logger.networking.notice("Creating document")
    var request = try request(.createDocument())

    let mp = MultiPartFormDataRequest()
    for field in try createFields(for: document) {
      mp.add(name: field.name, string: field.value)
    }

    try mp.add(name: "document", url: file, filename: filename)

    mp.addTo(request: &request)

    do {
      let _ = try await fetchData(for: request)
    } catch let RequestError.unexpectedStatusCode(code, _) where code == .contentTooLarge {
      throw DocumentCreateError.tooLarge
    } catch {
      Logger.networking.error("Error uploading document: \(error)")
      throw error
    }
  }

  public func upload(
    document: ProtoDocument, file: URL, filename: String,
    progress: (@Sendable (Int64, Int64) -> Void)?
  ) async throws -> UUID? {
    Logger.networking.notice("Uploading document")
    var request = try request(.createDocument())
    let fields = try createFields(for: document)

    let body = FileManager.default.temporaryDirectory
      .appendingPathComponent("upload-\(UUID().uuidString).multipart")
    defer { try? FileManager.default.removeItem(at: body) }
    let contentType = try await Self.writeUploadBody(
      fields: fields, file: file, filename: filename, to: body)
    request.httpMethod = "POST"
    request.setValue(contentType, forHTTPHeaderField: "Content-Type")

    let transferCategory = NetworkTransfer.category
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await urlSession.getUpload(
        for: request, fromFile: body, progress: progress
      ) { sent, received in
        NetworkTransfer.record(bytes: Int(sent + received), category: transferCategory)
      }
    } catch let error where error.isCancellationError {
      throw error
    } catch {
      Logger.networking.error("Error uploading document: \(error)")
      // Never sent again from here: the body may have arrived.
      throw RequestError.normalizingTransportFailure(error, path: NetworkPathProbe.sample())
    }

    guard let response = response as? HTTPURLResponse, let status = response.status else {
      throw RequestError.invalidResponse
    }
    switch status {
    case .ok:
      // The body is the task id as a JSON string; servers before the task
      // API answered "OK".
      return (try? JSONDecoder().decode(String.self, from: data)).flatMap(UUID.init(uuidString:))
    case .forbidden:
      throw RequestError.forbidden(body: data)
    case .unauthorized:
      throw RequestError.unauthorized(body: data)
    case .notAcceptable:
      throw RequestError.unsupportedVersion(sentVersion: Self.sentApiVersion(in: request))
    default:
      throw RequestError.unexpectedStatusCode(code: status, body: data)
    }
  }

  /// Off the main actor: copies the whole file.
  @concurrent
  private nonisolated static func writeUploadBody(
    fields: [(name: String, value: String)], file: URL, filename: String, to body: URL
  ) async throws -> String {
    let multipart = try MultiPartFormDataFile(url: body)
    for field in fields {
      try multipart.add(name: field.name, string: field.value)
    }
    try multipart.add(name: "document", file: file, filename: filename)
    return try multipart.finish()
  }

  public func documentID(checksum: String) async throws -> UInt? {
    try await send(
      endpoint: .documents(checksum: checksum), returns: ListResponse<ApiDocumentID>.self
    ).results.first?.id
  }

  public func delete(document: Document) async throws {
    Logger.networking.notice("Deleting document")
    try await delete(Document.self, endpoint: .document(id: document.id))
  }

  public func documents(filter: FilterState) throws -> ApiPagedSource<ApiDocument, Document> {
    Logger.networking.notice("Getting document sequence for filter")
    // The full list shape always carries object detail (`full_perms`), so every
    // cached row is renderable offline without a per-document round-trip.
    // `stableOrdering` because every consumer of this source *pages* it, and
    // page-offset paging over a non-unique ordering (which every sort field the
    // UI offers is) can drop or repeat rows across page boundaries. It only
    // disambiguates rows whose sort keys are equal, so no visible order changes.
    // Custom field sorts get no tiebreak; see `Endpoint.documents`.
    let cursor = try PageCursor<ApiDocument>(
      repository: self,
      initialURL: url(
        .documents(page: 1, filter: filter, searchApi: searchApi, stableOrdering: true)))
    return ApiPagedSource<ApiDocument, Document>(cursor: cursor, map: { $0.domain })
  }

  public func documents(modifiedAfter instant: Date) throws
    -> ApiPagedSource<ApiDocument, Document>
  {
    Logger.networking.notice("Getting document sequence modified after an instant")
    let cursor = try PageCursor<ApiDocument>(
      repository: self, initialURL: url(.documents(page: 1, modifiedAfter: instant)))
    return ApiPagedSource<ApiDocument, Document>(cursor: cursor, map: { $0.domain })
  }

  /// Cheap id-only projection (`fields=id`) in a few very large pages: the
  /// authoritative id set of a query.
  public func documentIDs(filter: FilterState) async throws -> [UInt] {
    Logger.networking.notice("Getting document id set for filter")
    // Page over a *unique* ordering: the result is consumed as a set, and paging
    // a non-unique one drops ids across page boundaries — which the reconcile
    // then reads as remote deletions and evicts from the cache.
    var filter = filter
    filter.sortField = .other("id")
    filter.sortOrder = .ascending
    return try await pageDocumentIDs(filter: filter, stableOrdering: false)
  }

  /// Same cheap projection, but in the *query's* order — the membership sweep
  /// writes these as `query_order` positions, so re-sorting them would rewrite
  /// every cached list to id order. Paging stays safe because `stableOrdering`
  /// appends `id` as a secondary key, which is what `documentIDs` gets by
  /// sorting on `id` outright. Custom field sorts are the exception: they page
  /// over a non-unique ordering (see `Endpoint.documents`).
  public func orderedDocumentIDs(filter: FilterState) async throws -> [UInt] {
    Logger.networking.notice("Getting ordered document id list for filter")
    return try await pageDocumentIDs(filter: filter, stableOrdering: true)
  }

  /// The sync snapshots in a few very large pages, like the id
  /// projection it extends.
  public func documentSyncSnapshots(filter: FilterState) async throws -> [DocumentSyncSnapshot] {
    Logger.networking.notice("Getting document sync snapshots for filter")
    let cursor = try PageCursor<ApiDocumentSyncSnapshot>(
      repository: self,
      initialURL: url(.documentSyncSnapshots(filter: filter, searchApi: searchApi)))
    return try await cursor.collectAll().map(\.domain)
  }

  private func pageDocumentIDs(
    filter: FilterState, stableOrdering: Bool
  ) async throws -> [UInt] {
    let cursor = try PageCursor<ApiDocumentID>(
      repository: self,
      initialURL: url(
        .documents(
          page: 1, filter: filter, pageSize: 25000, searchApi: searchApi, fields: ["id"],
          stableOrdering: stableOrdering)))
    return try await cursor.collectAll().map(\.id)
  }

  public func download(
    document: Document, original: Bool = false,
    progress: (@Sendable (Double) -> Void)? = nil
  ) async throws -> URL {
    try await streamDownload(document: document, original: original, progress: progress)
  }

  public func storedDownload(document: Document, original: Bool) async -> URL? {
    guard let contentStore else { return nil }
    let key = ContentStore.Key(
      serverID: connection.serverID,
      versionID: document.currentVersionID,
      kind: original ? .original : .archive)
    // Files only arrive at the canonical path by rename, so one that exists is
    // complete.
    return contentStore.exists(key) ? contentStore.url(for: key) : nil
  }

  public func storedText(document: Document) async -> String? {
    guard let contentStore else { return nil }
    if contentStore.isTemporary {
      do {
        return try await get(ApiDocument.self, endpoint: .document(id: document.id))?.content
      } catch {
        Logger.networking.error("Fetching a document's text failed: \(error)")
        return nil
      }
    }
    let key = ContentStore.Key(
      serverID: connection.serverID, versionID: document.currentVersionID, kind: .content)
    return await Self.readText(key, in: contentStore)
  }

  /// Off the main actor: decompressing a long text takes a while.
  private nonisolated static func readText(
    _ key: ContentStore.Key, in contentStore: ContentStore
  ) async -> String? {
    do {
      return try contentStore.text(for: key)
    } catch {
      Logger.networking.error("Reading a document's text failed: \(error)")
      return nil
    }
  }

  private func streamDownload(
    document: Document, original: Bool,
    progress: (@Sendable (Double) -> Void)?
  ) async throws -> URL {
    Logger.networking.notice("Downloading document (original: \(original))")

    // Two different notions of "version" here, deliberately kept apart:
    // `version` always addresses a concrete row and partitions the local cache
    // path, whereas `queryVersion` is nil unless the server actually reported
    // versions, so we don't append a redundant `?version=` to the request URL.
    let version = document.currentVersionID
    let queryVersion = document.versionQueryID

    // Without a staleness signal (modified timestamp) we can't validate a
    // cached blob — and recording one without `modified` would cache it
    // indefinitely with no way to detect server-side changes. Bypass the
    // ContentStore entirely in that case. Also fall back when there is no
    // store or no index to record in (host tests, mis-configured entitlement).
    guard let contentStore, let fileIndex, let modified = document.modified else {
      return try await fetchToTemp(
        documentID: document.id, original: original, version: queryVersion,
        progress: progress)
    }

    let key = ContentStore.Key(
      serverID: connection.serverID,
      versionID: version,
      kind: original ? .original : .archive)
    let inFlightKey = DownloadKey(content: key, modified: modified)

    // The index says whether the file is fresh; the disk says whether it is
    // still there. A row whose file went missing is a miss, and the download
    // below replaces the row.
    if try await Self.isFresh(key, modified: modified, in: fileIndex), contentStore.exists(key) {
      Logger.networking.info(
        "ContentStore hit for documentID \(document.id) version \(version) (original: \(original))"
      )
      // Not awaited: a hit must not wait on the writer. An open uses the
      // version's text too, so it counts for both.
      let textKey = ContentStore.Key(
        serverID: connection.serverID, versionID: version, kind: .content)
      Task { [fileIndex] in
        do {
          let now = Date()
          try await fileIndex.recordAccess(key, at: now)
          try await fileIndex.recordAccess(textKey, at: now)
        } catch {
          Logger.networking.debug("Recording a file access failed: \(error)")
        }
      }
      progress?(1.0)
      return contentStore.url(for: key)
    }

    // The version's checksum is the original's; for the archive the server
    // only reports it as the response's ETag.
    let versionChecksum =
      original ? document.versions.first { $0.id == version }?.checksum : nil
    return try await inFlightDownloads.run(key: inFlightKey, progress: progress) {
      @MainActor [contentStore, fileIndex] report in
      // `/preview` rather than `/download`: same file, but it supports
      // `If-None-Match`, which `/download` ignores. Without an archive version
      // the server serves the original for an archive request too, but sends
      // no ETag for it, so ask for the original outright.
      let requestOriginal = original || document.archivedFileName == nil
      @MainActor func fetch(ifNoneMatch checksum: String?) async throws -> (URL, URLResponse) {
        var request =
          requestOriginal
          ? try self.request(
            .preview(documentId: document.id, original: true, version: queryVersion))
          : try self.downloadRequest(documentID: document.id, version: queryVersion)
        // A 304 must reach this code rather than be resolved by `URLCache`.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let checksum {
          request.setValue("\"\(checksum)\"", forHTTPHeaderField: "If-None-Match")
        }
        // Coalesced callers share this one task, so its bytes are recorded once.
        let (tempURL, response): (URL, URLResponse)
        do {
          (tempURL, response) = try await self.urlSession.getDownload(
            for: request, progress: report, onTransfer: Self.recordDocumentTransfer)
        } catch {
          throw RequestError.normalizingTransportFailure(error, path: NetworkPathProbe.sample())
        }
        if (response as? HTTPURLResponse)?.statusCode != 304 {
          try self.validateDownloadResponse(response, request: request)
        }
        return (tempURL, response)
      }

      @MainActor func record(checksum: String?, storedAt: Date = Date()) async {
        do {
          try await fileIndex.recordStore(
            key, documentID: document.id, size: contentStore.size(of: key) ?? 0,
            modified: modified, checksum: checksum, storedAt: storedAt, accessed: true)
        } catch {
          // The file is in place; it just isn't accounted for until the next
          // download of it, and the walk removes it meanwhile if it ages.
          Logger.networking.error("Recording a downloaded file in the index failed: \(error)")
        }
      }

      // `modified` also changes on metadata-only edits, while the checksum
      // changes only with the file, so a stored file is offered for a 304.
      let storedChecksum =
        contentStore.exists(key) ? try await Self.storedChecksum(key, in: fileIndex) : nil
      var (tempURL, response) = try await fetch(ifNoneMatch: storedChecksum)

      if (response as? HTTPURLResponse)?.statusCode == 304 {
        try? FileManager.default.removeItem(at: tempURL)
        // A reclaim pass that claimed the old row meanwhile unlinks the file
        // unless it was modified after that row's `storedAt`. Dating the kept
        // file to the new row's `storedAt` gives it the same protection as a
        // replaced file; a touch that fails means the file is already gone.
        let storedAt = Date()
        if (try? contentStore.touch(key, at: storedAt)) != nil {
          Logger.networking.info(
            "Stored file for documentID \(document.id) version \(version) is unchanged (original: \(original))"
          )
          await record(checksum: storedChecksum, storedAt: storedAt)
          report(1.0)
          return contentStore.url(for: key)
        }
        // Reclaimed while the request was out.
        (tempURL, response) = try await fetch(ifNoneMatch: nil)
      }

      // File first, row second: a file without a row is removed by the repair
      // walk once it is old enough, a row without a file would be served.
      let url = try contentStore.store(key, movingFrom: tempURL)
      await record(checksum: Self.entityTag(of: response) ?? versionChecksum)
      return url
    }
  }

  /// The checksum recorded for `key`. A failed lookup counts as none.
  private nonisolated static func storedChecksum(
    _ key: ContentStore.Key, in fileIndex: any FileIndex
  ) async throws -> String? {
    do {
      return try await fileIndex.storedChecksum(key)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      Logger.networking.debug("File index lookup failed, sending no validator: \(error)")
      return nil
    }
  }

  /// The response's ETag without quotes or weak prefix. paperless-ngx sets it
  /// to the served file's checksum.
  nonisolated static func entityTag(of response: URLResponse) -> String? {
    guard var tag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") else {
      return nil
    }
    if tag.hasPrefix("W/") { tag.removeFirst(2) }
    tag = tag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    return tag.isEmpty ? nil : tag
  }

  /// Whether the index has a fresh entry for `key`. A failed lookup is a miss.
  private nonisolated static func isFresh(
    _ key: ContentStore.Key, modified: Date, in fileIndex: any FileIndex
  ) async throws -> Bool {
    do {
      return try await fileIndex.isFresh(key, modified: modified)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      Logger.networking.debug("File index lookup failed, treating as a miss: \(error)")
      return false
    }
  }

  private func fetchToTemp(
    documentID: UInt, original: Bool, version: UInt?,
    progress: (@Sendable (Double) -> Void)?
  ) async throws -> URL {
    let request = try request(
      .download(documentId: documentID, original: original, version: version))
    let (tempURL, response): (URL, URLResponse)
    do {
      (tempURL, response) = try await urlSession.getDownload(
        for: request, progress: progress, onTransfer: Self.recordDocumentTransfer)
    } catch {
      throw RequestError.normalizingTransportFailure(error, path: NetworkPathProbe.sample())
    }
    try validateDownloadResponse(response, request: request)

    let dest = URL(
      fileURLWithPath: NSTemporaryDirectory(), isDirectory: true
    ).appendingPathComponent(
      response.suggestedFilename ?? "document")
    if FileManager.default.fileExists(atPath: dest.path) {
      _ = try FileManager.default.replaceItemAt(dest, withItemAt: tempURL)
    } else {
      try FileManager.default.moveItem(at: tempURL, to: dest)
    }
    return dest
  }

  private nonisolated func validateDownloadResponse(
    _ response: URLResponse, request: URLRequest
  ) throws {
    guard let http = response as? HTTPURLResponse, let status = http.status else {
      throw RequestError.invalidResponse
    }
    guard status == .ok else {
      switch status {
      case .forbidden:
        throw RequestError.forbidden(body: Data())
      case .unauthorized:
        throw RequestError.unauthorized(body: Data())
      case .notAcceptable:
        throw RequestError.unsupportedVersion(sentVersion: nil)
      default:
        throw RequestError.unexpectedStatusCode(code: status, body: Data())
      }
    }
  }

  // MARK: - Text

  /// Keep a document's full text in the content store, filed under the
  /// version and `modified` it was fetched against. Never for truncated text,
  /// so never from a list, and not in a temporary store. Failures are logged,
  /// not thrown: the text rides along with a fetch that has already succeeded.
  func storeText(
    _ text: String, documentID: UInt, versionID: UInt, modified: Date?, accessed: Bool
  ) async {
    guard let contentStore, !contentStore.isTemporary, let fileIndex, let modified else { return }
    let key = ContentStore.Key(
      serverID: connection.serverID, versionID: versionID, kind: .content)
    await Self.storeText(
      text, key: key, documentID: documentID, modified: modified, accessed: accessed,
      in: contentStore, index: fileIndex)
  }

  /// Off the main actor: compressing a long text takes a while.
  private nonisolated static func storeText(
    _ text: String, key: ContentStore.Key, documentID: UInt, modified: Date, accessed: Bool,
    in contentStore: ContentStore, index fileIndex: any FileIndex
  ) async {
    let checksum = ContentStore.checksum(of: text)
    do {
      var storedAt = Date()
      // An unchanged text is re-dated rather than rewritten, as a 304 is: the
      // touch protects it from a reclaim that claimed the old row.
      let stored = contentStore.exists(key) ? try? await fileIndex.storedChecksum(key) : nil
      if stored != checksum || (try? contentStore.touch(key, at: storedAt)) == nil {
        try contentStore.storeText(text, for: key)
        storedAt = Date()
      }
      try await fileIndex.recordText(
        text, at: key, documentID: documentID, size: contentStore.size(of: key) ?? 0,
        modified: modified, checksum: checksum, storedAt: storedAt, accessed: accessed)
    } catch {
      Logger.networking.error("Storing a document's text failed: \(error)")
    }
  }

  public func tag(id: UInt) async throws -> Tag? {
    try await get(ApiTag.self, endpoint: .tag(id: id))?.domain
  }

  public func create(tag: ProtoTag) async throws -> Tag {
    let apiTag: ApiTag = try await create(
      element: ApiTagCreate(from: tag), endpoint: .createTag(), returns: ApiTag.self)
    return apiTag.domain
  }

  public func update(tag: Tag) async throws -> Tag {
    let apiTag: ApiTag = try await update(
      element: ApiTagUpdate(from: tag), endpoint: .tag(id: tag.id), returns: ApiTag.self)
    return apiTag.domain
  }

  public func delete(tag: Tag) async throws {
    try await delete(Tag.self, endpoint: .tag(id: tag.id))
  }

  public func tags() async throws -> [Tag] {
    let cursor = try PageCursor<ApiTag>(
      repository: self,
      initialURL: url(.tags()))
    return try await cursor.collectAll().flattenedUnique.map(\.domain)
  }

  public func correspondent(id: UInt) async throws -> Correspondent? {
    try await get(ApiCorrespondent.self, endpoint: .correspondent(id: id))?.domain
  }

  public func create(correspondent: ProtoCorrespondent) async throws -> Correspondent {
    let api: ApiCorrespondent = try await create(
      element: ApiCorrespondentCreate(from: correspondent),
      endpoint: .createCorrespondent(),
      returns: ApiCorrespondent.self)
    return api.domain
  }

  public func update(correspondent: Correspondent) async throws -> Correspondent {
    let api: ApiCorrespondent = try await update(
      element: ApiCorrespondentUpdate(from: correspondent),
      endpoint: .correspondent(id: correspondent.id),
      returns: ApiCorrespondent.self)
    return api.domain
  }

  public func delete(correspondent: Correspondent) async throws {
    try await delete(Correspondent.self, endpoint: .correspondent(id: correspondent.id))
  }

  public func correspondents() async throws -> [Correspondent] {
    let cursor = try PageCursor<ApiCorrespondent>(
      repository: self,
      initialURL: url(.correspondents()))
    return try await cursor.collectAll().map(\.domain)
  }

  public func documentType(id: UInt) async throws -> DocumentType? {
    try await get(ApiDocumentType.self, endpoint: .documentType(id: id))?.domain
  }

  public func create(documentType: ProtoDocumentType) async throws -> DocumentType {
    let api: ApiDocumentType = try await create(
      element: ApiDocumentTypeCreate(from: documentType),
      endpoint: .createDocumentType(),
      returns: ApiDocumentType.self)
    return api.domain
  }

  public func update(documentType: DocumentType) async throws -> DocumentType {
    let api: ApiDocumentType = try await update(
      element: ApiDocumentTypeUpdate(from: documentType),
      endpoint: .documentType(id: documentType.id),
      returns: ApiDocumentType.self)
    return api.domain
  }

  public func delete(documentType: DocumentType) async throws {
    try await delete(DocumentType.self, endpoint: .documentType(id: documentType.id))
  }

  public func documentTypes() async throws -> [DocumentType] {
    let cursor = try PageCursor<ApiDocumentType>(
      repository: self,
      initialURL: url(.documentTypes()))
    return try await cursor.collectAll().map(\.domain)
  }

  public func document(id: UInt) async throws -> Document? {
    try await document(id: id, accessed: true)
  }

  /// - Parameter accessed: whether the document is being opened, as opposed to
  ///   synced; see ``FileIndex/recordStore``.
  private func document(id: UInt, accessed: Bool) async throws -> Document? {
    guard let fetched = try await get(ApiDocument.self, endpoint: .document(id: id)) else {
      return nil
    }
    let document = fetched.domain
    // The detail endpoint sends the full text, so the open keeps it too.
    if let content = fetched.content {
      await storeText(
        content, documentID: document.id, versionID: document.currentVersionID,
        modified: document.modified, accessed: accessed)
    }
    return document
  }

  public func documents(ids: [UInt]) async throws -> [Document] {
    guard !ids.isEmpty else { return [] }
    guard supports(feature: .documentIDFilter) else {
      return try await syncedOneByOne(ids: ids)
    }
    return try await send(endpoint: .documents(ids: ids), returns: ListResponse<ApiDocument>.self)
      .results.map(\.domain)
  }

  public func fetchContents(ids: [UInt]) async throws -> Set<UInt> {
    guard !ids.isEmpty else { return [] }
    // Each detail request keeps its text.
    guard supports(feature: .documentIDFilter) else {
      return Set(try await syncedOneByOne(ids: ids).map(\.id))
    }
    let results = try await send(
      endpoint: .documentContents(ids: ids), returns: ListResponse<ApiDocumentContent>.self
    ).results
    for document in results {
      guard let content = document.content else { continue }
      await storeText(
        content, documentID: document.id, versionID: document.currentVersionID,
        modified: document.modified, accessed: false)
    }
    return Set(results.filter { $0.content != nil }.map(\.id))
  }

  /// A batch on a backend without the id filter. Batches come from the sync,
  /// so none of them counts as an access.
  private func syncedOneByOne(ids: [UInt]) async throws -> [Document] {
    var documents: [Document] = []
    for id in ids {
      try Task.checkCancellation()
      if let document = try await document(id: id, accessed: false) { documents.append(document) }
    }
    return documents
  }

  public func document(asn: UInt) async throws -> Document? {
    Logger.networking.notice("Getting document by ASN")

    let rule = FilterRule(ruleType: .asn, value: .number(value: Int(asn)))!
    let decoded = try await send(
      endpoint: .documents(page: 1, rules: [rule]),
      returns: ListResponse<ApiDocument>.self)

    guard decoded.count > 0, !decoded.results.isEmpty else {
      Logger.networking.notice("Got empty document result (ASN not found)")
      return nil
    }
    return decoded.results.first?.domain
  }

  public func metadata(documentId: UInt) async throws -> Metadata {
    try await send(endpoint: .metadata(documentId: documentId), returns: ApiMetadata.self).domain
  }

  public func notes(documentId: UInt) async throws -> [Document.Note] {
    try await send(endpoint: .notes(documentId: documentId), returns: [ApiDocumentNote].self)
      .map(\.domain)
  }

  public func createNote(documentId: UInt, note: ProtoDocument.Note) async throws -> [Document.Note]
  {
    try await send(
      .post,
      endpoint: .notes(documentId: documentId),
      body: ApiDocumentNoteCreate(from: note),
      returns: [ApiDocumentNote].self
    ).map(\.domain)
  }

  public func deleteNote(id: UInt, documentId: UInt) async throws -> [Document.Note] {
    try await send(
      .delete,
      endpoint: .note(documentId: documentId, noteId: id),
      returns: [ApiDocumentNote].self
    ).map(\.domain)
  }

  public func trash() async throws -> [Document] {
    Logger.networking.notice("Getting trash documents")
    let endpoint = Endpoint.trash(page: 1, pageSize: 100_000)
    let cursor = try PageCursor<ApiDocument>(repository: self, initialURL: url(endpoint))
    return try await cursor.collectAll().map(\.domain)
  }

  private enum TrashAction: String, Encodable {
    case restore
    case empty
  }

  private struct TrashActionRequest: Encodable {
    let action: TrashAction
    let documents: [UInt]
  }

  public func restoreTrash(documents: [UInt]) async throws {
    try await performTrashAction(.restore, documents: documents)
  }

  public func emptyTrash(documents: [UInt]) async throws {
    try await performTrashAction(.empty, documents: documents)
  }

  private func performTrashAction(_ action: TrashAction, documents: [UInt]) async throws {
    Logger.networking.notice("Sending trash action \(action.rawValue)")
    try await send(
      .post,
      endpoint: .trash(),
      body: TrashActionRequest(action: action, documents: documents))
  }

  private func nextAsnCompatibility() async throws -> UInt {
    Logger.networking.notice("Getting next ASN with legacy compatibility method")

    let decoded = try await send(
      endpoint: .documents(page: 1, filter: .empty, pageSize: 1, fullPerms: false),
      returns: ListResponse<ApiDocument>.self)
    return (decoded.results.first?.archive_serial_number ?? 0) + 1
  }

  private func nextAsnDirectEndpoint() async throws -> UInt {
    Logger.networking.notice("Getting next ASN with dedicated endpoint")
    let asn = try await send(endpoint: .nextAsn(), returns: UInt.self)
    Logger.networking.notice("Have next ASN \(asn)")
    return asn
  }

  public func nextAsn() async throws -> UInt {
    if supports(feature: .nextAsnEndpoint) {
      try await nextAsnDirectEndpoint()
    } else {
      try await nextAsnCompatibility()
    }
  }

  public func users() async throws -> [User] {
    let cursor = try PageCursor<ApiUser>(
      repository: self,
      initialURL: url(.users()))
    return try await cursor.collectAll().map(\.domain)
  }

  public func groups() async throws -> [UserGroup] {
    let cursor = try PageCursor<ApiUserGroup>(
      repository: self,
      initialURL: url(.groups()))
    return try await cursor.collectAll().map(\.domain)
  }

  public func thumbnail(document: Document) async throws -> Image? {
    let data = try await thumbnailData(document: document)
    guard let image = Image(data: data) else {
      Logger.networking.error("Thumbnail data did not decode as image")
      return nil
    }
    return image
  }

  public func thumbnailData(document: Document) async throws -> Data {
    let request = try thumbnailRequest(document: document)
    do {
      let (data, _) = try await fetchData(for: request, cachePolicy: .returnCacheDataElseLoad)
      return data
    } catch is CancellationError {
      Logger.networking.trace("Thumbnail data request task was cancelled")
      throw CancellationError()
    } catch {
      Logger.networking.error(
        "Error getting thumbnail data for document \(document.id, privacy: .public): \(error)")
      throw error
    }
  }

  private nonisolated
    func addTokenTo(request: inout URLRequest)
  {
    Self.addTokenTo(request: &request, token: connection.token)
  }

  private nonisolated
    static func addTokenTo(request: inout URLRequest, token: String?)
  {
    let tokenStr = sanitize(token: token)
    if let token {
      Logger.networking.debug("Adding token to request: \(tokenStr, privacy: .public)")
      request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
    } else {
      Logger.networking.info("NOT adding token to request (token is nil)")
      addCSRFTokenTo(request: &request)
    }
  }

  /// Without a token the server authenticates through its session cookie
  /// (e.g. with `PAPERLESS_AUTO_LOGIN_USERNAME`), and Django rejects unsafe
  /// methods that lack a CSRF token. HTTPS requests also need a same-origin
  /// `Referer`.
  nonisolated
    static func addCSRFTokenTo(request: inout URLRequest, cookies: HTTPCookieStorage = .shared)
  {
    guard let url = request.url,
      let csrf = cookies.cookies(for: url)?.first(where: { $0.name == "csrftoken" })?.value
    else { return }
    request.setValue(csrf, forHTTPHeaderField: "X-CSRFToken")
    if let scheme = url.scheme, let host = url.host() {
      let port = url.port.map { ":\($0)" } ?? ""
      request.setValue("\(scheme)://\(host)\(port)/", forHTTPHeaderField: "Referer")
    }
  }

  public func downloadRequest(documentID: UInt, version: UInt?) throws -> URLRequest {
    try request(.preview(documentId: documentID, original: false, version: version))
  }

  public nonisolated
    func thumbnailRequest(document: Document) throws -> URLRequest
  {
    Logger.networking.debug("Get thumbnail for document \(document.id, privacy: .public)")
    return try thumbnailRequest(documentID: document.id, version: document.versionQueryID)
  }

  public nonisolated
    func thumbnailRequest(documentID: UInt, version: UInt?) throws -> URLRequest
  {
    let url = try url(Endpoint.thumbnail(documentId: documentID, version: version))

    var request = URLRequest(url: url)
    addTokenTo(request: &request)
    connection.extraHeaders.apply(toRequest: &request)

    return request
  }

  public func suggestions(documentId: UInt) async throws -> Suggestions {
    Logger.networking.notice("Get suggestions")
    return try await send(
      endpoint: .suggestions(documentId: documentId), returns: ApiSuggestions.self
    ).domain
  }

  // MARK: Saved views

  public func savedViews() async throws -> [SavedView] {
    let cursor = try PageCursor<ApiSavedView>(
      repository: self,
      initialURL: url(.savedViews()))
    return try await cursor.collectAll().map(\.domain)
  }

  public func create(savedView view: ProtoSavedView) async throws -> SavedView {
    let api: ApiSavedView = try await create(
      element: ApiSavedViewCreate(from: view),
      endpoint: .createSavedView(),
      returns: ApiSavedView.self)
    return api.domain
  }

  public func update(savedView view: SavedView) async throws -> SavedView {
    let api: ApiSavedView = try await update(
      element: ApiSavedViewUpdate(from: view),
      endpoint: .savedView(id: view.id),
      returns: ApiSavedView.self)
    return api.domain
  }

  public func delete(savedView view: SavedView) async throws {
    try await delete(SavedView.self, endpoint: .savedView(id: view.id))
  }

  // MARK: Storage paths

  public func storagePaths() async throws -> [StoragePath] {
    let cursor = try PageCursor<ApiStoragePath>(
      repository: self,
      initialURL: url(.storagePaths()))
    return try await cursor.collectAll().map(\.domain)
  }

  public func create(storagePath: ProtoStoragePath) async throws -> StoragePath {
    let api: ApiStoragePath = try await create(
      element: ApiStoragePathCreate(from: storagePath),
      endpoint: .createStoragePath(),
      returns: ApiStoragePath.self)
    return api.domain
  }

  public func update(storagePath: StoragePath) async throws -> StoragePath {
    let api: ApiStoragePath = try await update(
      element: ApiStoragePathUpdate(from: storagePath),
      endpoint: .storagePath(id: storagePath.id),
      returns: ApiStoragePath.self)
    return api.domain
  }

  public func delete(storagePath: StoragePath) async throws {
    try await delete(StoragePath.self, endpoint: .storagePath(id: storagePath.id))
  }

  // MARK: Custom fields

  public func customFields() async throws -> [CustomField] {
    let cursor = try PageCursor<ApiCustomField>(
      repository: self,
      initialURL: url(.customFields()))
    return try await cursor.collectAll().map(\.domain)
  }

  /// Backstop: callers hide editing on these backends.
  private func requireCustomFieldEditing() throws {
    guard supports(feature: .customFieldEditing) else {
      throw RequestError.unsupportedVersion(sentVersion: effectiveApiVersion)
    }
  }

  public func create(customField: ProtoCustomField) async throws -> CustomField {
    try requireCustomFieldEditing()
    let api: ApiCustomField = try await create(
      element: ApiCustomFieldCreate(from: customField),
      endpoint: .createCustomField(),
      returns: ApiCustomField.self)
    return api.domain
  }

  public func update(customField: CustomField) async throws -> CustomField {
    try requireCustomFieldEditing()
    let api: ApiCustomField = try await update(
      element: ApiCustomFieldUpdate(from: customField),
      endpoint: .customField(id: customField.id),
      returns: ApiCustomField.self)
    return api.domain
  }

  public func delete(customField: CustomField) async throws {
    try requireCustomFieldEditing()
    try await delete(CustomField.self, endpoint: .customField(id: customField.id))
  }

  // MARK: Server configuration

  public func serverConfiguration() async throws -> ServerConfiguration {
    let configurations = try await send(
      endpoint: .appConfiguration(), returns: [ApiServerConfiguration].self)

    guard let firstConfig = configurations.first else {
      Logger.networking.error("No server configuration found")
      throw RequestError.invalidResponse
    }

    return firstConfig.domain
  }

  public func remoteVersion() async throws -> RemoteVersion {
    try await send(endpoint: .remoteVersion(), returns: ApiRemoteVersion.self).domain
  }

  // MARK: Others

  public func currentUser() async throws -> User {
    try await uiSettings().user
  }

  public func uiSettings() async throws -> UISettings {
    try await send(endpoint: .uiSettings(), returns: ApiUISettings.self).domain
  }

  public func update(settings: UISettingsSettings) async throws {
    let current = try await sendForData(endpoint: .uiSettings())
    let body = try ApiUISettingsSettings(from: settings)
      .postBody(mergingInto: current, encoder: encoder)
    try await send(.post, endpoint: .uiSettings(), jsonBody: body)
  }

  public func tasks(limit: UInt) async throws -> [PaperlessTask] {
    if supports(feature: .taskListEnvelope) {
      return try await send(
        endpoint: .tasks(name: .consumeFile, acknowledged: false, pageSize: limit),
        returns: ListResponse<ApiTaskV10>.self
      ).results.map(\.domain)
    } else {
      // V9 backends do not paginate the tasks endpoint; the limit is ignored.
      return try await send(
        endpoint: .tasks(name: .consumeFile, acknowledged: false),
        returns: [ApiTaskV9].self
      ).map(\.domain)
    }
  }

  public func tasks() throws -> AnyTaskSource {
    if supports(feature: .taskListEnvelope) {
      let initial = try url(.tasks(name: .consumeFile, acknowledged: false, pageSize: 100))
      let cursor = PageCursor<ApiTaskV10>(repository: self, initialURL: initial)
      return AnyTaskSource(
        ApiPagedSource<ApiTaskV10, PaperlessTask>(cursor: cursor, map: { $0.domain }))
    } else {
      return AnyTaskSource(ApiTaskSourceV9(repository: self))
    }
  }

  public func task(id: UInt) async throws -> PaperlessTask? {
    do {
      if supports(feature: .taskListEnvelope) {
        return try await send(endpoint: .task(id: id), returns: ApiTaskV10.self).domain
      } else {
        return try await send(endpoint: .task(id: id), returns: ApiTaskV9.self).domain
      }
    } catch RequestError.unexpectedStatusCode(code: .notFound, _) {
      return nil
    }
  }

  public func task(uuid: UUID) async throws -> PaperlessTask? {
    if supports(feature: .taskListEnvelope) {
      try await send(endpoint: .tasks(taskID: uuid), returns: ListResponse<ApiTaskV10>.self)
        .results.first?.domain
    } else {
      try await send(endpoint: .tasks(taskID: uuid), returns: [ApiTaskV9].self).first?.domain
    }
  }

  public func acknowledge(tasks ids: [UInt]) async throws {
    let endpoint: Endpoint =
      if supports(feature: .taskAcknowledgeEndpoint) {
        .acknowlegdeTasks()
      } else {
        .acknowlegdeTasksV1()
      }

    try await send(.post, endpoint: endpoint, body: ["tasks": ids])
  }

  // An unseeded server waits on this probe before its first render, so it
  // gives up well short of URLSession's 60 s default.
  nonisolated private static let versionProbeTimeout: TimeInterval = 10

  /// What the header probe learned.
  enum VersionProbe {
    case found(BackendVersions)
    /// The server answered without usable version headers.
    case noHeaders
    /// No answer at all: the request failed in transport (timed out, refused,
    /// offline). The Accept-version fallback would only wait out the same
    /// failure again.
    case unreachable
  }

  private static func loadBackendVersions(
    urlSession: URLSession, connection: Connection
  ) async -> VersionProbe {
    Logger.networking.info("Getting backend versions")
    do {
      // @TODO: Maybe switch to `/api/remote_version`

      guard let url = Endpoint.uiSettings().url(url: connection.url) else {
        Logger.networking.error("Unable to create URL for determining backend version")
        return .noHeaders
      }

      var request = URLRequest(url: url, timeoutInterval: versionProbeTimeout)
      request.cachePolicy = .reloadIgnoringLocalCacheData
      Self.addTokenTo(request: &request, token: connection.token)
      connection.extraHeaders.apply(toRequest: &request)

      // Use the raw URLSession directly: paperless-ngx sets X-Version / X-Api-Version on every
      // response via middleware, so we want to read them even when the body request would have
      // failed (e.g. the authenticated user lacks permissions to view /api/ui_settings/, which
      // would otherwise throw forbidden before we ever see the headers).
      let (_, res) = try await urlSession.getData(for: request)

      guard let res = res as? HTTPURLResponse else {
        Logger.networking.error("Unable to get API and backend version: Not an HTTP response")
        return .noHeaders
      }

      if res.statusCode != 200 {
        Logger.networking.warning(
          "Status code for version request was \(res.statusCode), not 200 — continuing with version headers from the response anyway."
        )
      }

      let backend1 = res.value(forHTTPHeaderField: "X-Version")
      let backend2 = res.value(forHTTPHeaderField: "x-version")

      guard let backend1, let backend2 else {
        Logger.networking.error("Unable to get API and backend version: X-Version not found")
        return .noHeaders
      }
      let backend = [backend1, backend2].compactMap { $0 }.first!

      guard let backendVersion = Version(backend) else {
        Logger.networking.error("Unable to get API and backend version: Invalid format \(backend)")
        return .noHeaders
      }

      guard let apiVersion = res.value(forHTTPHeaderField: "X-Api-Version"),
        let apiVersion = UInt(apiVersion)
      else {
        Logger.networking.error("Unable to get API and backend version: X-Api-Version not found")
        return .noHeaders
      }

      return .found(BackendVersions(apiVersion: apiVersion, backendVersion: backendVersion))
    } catch {
      Logger.networking.error(
        "Unable to get API and backend version, error: \(String(describing: error))")
      return error is URLError ? .unreachable : .noHeaders
    }
  }

  // Fallback for when we can't read X-Api-Version off the canonical probe.
  // Tries GET /api/ui_settings/ with Accept: application/json; version=N, counting down from max to min,
  // stopping when the backend stops returning 406 (any other status = accepted).
  // Mirrors but isn't shared with LoginViewModel's pre-auth probe.
  private static func iterateAcceptedApiVersion(
    urlSession: URLSession, connection: Connection
  ) async -> UInt? {
    guard let url = Endpoint.uiSettings().url(url: connection.url) else {
      return nil
    }

    Logger.networking.info(
      "Header probe failed; iterating API versions to find one the backend accepts")

    for v in stride(
      from: Int(maximumApiVersion), through: Int(minimumApiVersion), by: -1)
    {
      var request = URLRequest(url: url, timeoutInterval: versionProbeTimeout)
      request.cachePolicy = .reloadIgnoringLocalCacheData
      addTokenTo(request: &request, token: connection.token)
      connection.extraHeaders.apply(toRequest: &request)
      request.setValue(
        "application/json; version=\(v)", forHTTPHeaderField: "Accept")

      do {
        let (_, response) = try await urlSession.getData(for: request)
        guard let response = response as? HTTPURLResponse else { continue }
        if response.statusCode != 406 {
          return UInt(v)
        }
      } catch {
        Logger.networking.warning(
          "Iteration probe network error at version \(v): \(String(describing: error))")
        // Network errors mean we can't tell whether this version was
        // accepted; bail out rather than continue iterating with the same
        // doomed connection.
        return nil
      }
    }

    Logger.networking.error(
      "Iteration probe: backend rejected every API version in [\(minimumApiVersion), \(maximumApiVersion)]"
    )
    return nil
  }

  public func supports(feature: BackendFeature) -> Bool {
    guard let backendVersion, let apiVersion else { return false }
    return feature.isSupported(on: backendVersion, api: apiVersion)
  }

  // MARK: - Share links

  public func shareLinks(documentId: UInt) async throws -> [DataModel.ShareLink] {
    try await send(
      endpoint: .shareLinks(documentId: documentId),
      returns: [ApiShareLink].self
    ).map(\.domain)
  }

  public func create(shareLink: ProtoShareLink) async throws -> DataModel.ShareLink {
    let api: ApiShareLink = try await create(
      element: ApiShareLinkCreate(from: shareLink),
      endpoint: .createShareLink(),
      returns: ApiShareLink.self)
    return api.domain
  }

  public func delete(shareLink: DataModel.ShareLink) async throws {
    try await delete(ShareLink.self, endpoint: .shareLink(id: shareLink.id))
  }
}
