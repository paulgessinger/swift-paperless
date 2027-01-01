//
//  Repository.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 18.03.23.
//

import DataModel
import Foundation
import SwiftUI

public enum DocumentCreateError: Error {
  case tooLarge
}

public enum DocumentDownloadEvent {
  case progress
  case complete
}

@MainActor
public protocol Repository<Documents, Tasks>: Sendable {
  // Concrete source types each conformer returns. Primary associated types
  // so `any Repository` (unconstrained) still works at storage sites — the
  // existential erases the source types back to `any PagedSource<Document>`
  // / `any PagedSource<PaperlessTask>` at call sites. Decorators like
  // `NeedsAuthRepository<Wrapped>` keep the types concrete: their wrappers
  // (`InterceptingDocumentSource<Wrapped.Documents>`) carry no existentials.
  associatedtype Documents: PagedSource where Documents.Element == Document
  associatedtype Tasks: PagedSource where Tasks.Element == PaperlessTask

  /// Write only `fields` of `document`, leaving everything else as the
  /// server has it. `removingInboxTags` also removes the inbox tags, including
  /// ones only the server's document has.
  func update(
    document: Document, changing fields: Set<WritableDocumentField>, removingInboxTags: Bool
  ) async throws -> Document

  /// Remove every inbox tag from the document as the server has it, leaving
  /// its other fields alone.
  func removeInboxTags(documentID: UInt) async throws -> Document

  func delete(document: Document) async throws
  func create(document: ProtoDocument, file: URL, filename: String) async throws

  /// Creates a document like ``create(document:file:filename:)``, streaming
  /// the file from disk.
  ///
  /// - Parameter progress: body bytes sent so far and the body's length.
  /// - Returns: the id of the server task that consumes the file, or `nil`
  ///   from a server that does not name it.
  func upload(
    document: ProtoDocument, file: URL, filename: String,
    progress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)?
  ) async throws -> UUID?

  /// The request of an ``upload(document:file:filename:progress:)``, for a
  /// caller that sends it on a session of its own. Its multipart body is
  /// written to `body`, replacing a file there. Read the answer with
  /// ``UploadResponse/taskUUID(data:response:sentVersion:)``.
  ///
  /// - Returns: `nil` from a repository that takes documents without a request.
  func uploadRequest(
    document: ProtoDocument, file: URL, filename: String, body: URL
  ) async throws -> URLRequest?

  /// The id of the document whose original file has `checksum`, as the server
  /// computes it (MD5 before paperless-ngx 3.0, SHA-256 from it), or `nil`.
  func documentID(checksum: String) async throws -> UInt?

  // MARK: Tags

  func tag(id: UInt) async throws -> Tag?
  func create(tag: ProtoTag) async throws -> Tag
  func update(tag: Tag) async throws -> Tag
  func delete(tag: Tag) async throws
  func tags() async throws -> [Tag]

  // MARK: Correspondent

  func correspondent(id: UInt) async throws -> Correspondent?
  func create(correspondent: ProtoCorrespondent) async throws -> Correspondent
  func update(correspondent: Correspondent) async throws -> Correspondent
  func delete(correspondent: Correspondent) async throws
  func correspondents() async throws -> [Correspondent]

  // MARK: Document type

  func documentType(id: UInt) async throws -> DocumentType?
  func create(documentType: ProtoDocumentType) async throws -> DocumentType
  func update(documentType: DocumentType) async throws -> DocumentType
  func delete(documentType: DocumentType) async throws
  func documentTypes() async throws -> [DocumentType]

  // MARK: Documents

  func document(id: UInt) async throws -> Document?
  func document(asn: UInt) async throws -> Document?

  /// The documents with the given ids that exist, in no particular order.
  func documents(ids: [UInt]) async throws -> [Document]

  /// Fetch the full text of the documents with the given ids and keep it in
  /// the content store. Returns the ids the server sent a text for.
  func fetchContents(ids: [UInt]) async throws -> Set<UInt>

  func documents(filter: FilterState) throws -> Documents

  /// The documents whose `modified` is later than `instant`, oldest change
  /// first. May also return documents modified earlier: the bound is a lower
  /// limit for the server, not an exact cut, so the caller compares `modified`
  /// itself.
  ///
  /// No default, so a wrapper cannot inherit one that bypasses what it wraps.
  func documents(modifiedAfter instant: Date) throws -> Documents

  /// The complete set of document IDs matching a query, in *id* order, for a
  /// caller that consumes it as a set.
  ///
  /// The ordering is not the query's own: see ``pagedDocumentIDs(filter:)``.
  /// A caller that keeps the order wants ``orderedDocumentIDs(filter:)``.
  ///
  /// Deliberately has no default: only the API layer can express the cheap
  /// `fields=id` projection, and a default would let a conformer silently
  /// inherit the expensive full-list paging instead. Conformers that can't do
  /// better spell that out by calling `pagedDocumentIDs(filter:)`.
  func documentIDs(filter: FilterState) async throws -> [UInt]

  /// The complete list of document IDs matching a query **in the query's own
  /// sort order** — backs the saved-view membership sweep, which writes them
  /// straight into `query_order` as positions.
  ///
  /// Same projection concern as ``documentIDs(filter:)``, hence no default;
  /// conformers that can't project server-side call
  /// ``pagedOrderedDocumentIDs(filter:)``.
  func orderedDocumentIDs(filter: FilterState) async throws -> [UInt]

  /// The ``DocumentSyncSnapshot`` of every document matching a query, in id
  /// order: what the document sweep compares against the cached rows.
  ///
  /// No default, for the reason ``documentIDs(filter:)`` has none; conformers
  /// that can't project server-side call ``pagedDocumentSyncSnapshots(filter:)``.
  func documentSyncSnapshots(filter: FilterState) async throws -> [DocumentSyncSnapshot]

  func nextAsn() async throws -> UInt

  func metadata(documentId: UInt) async throws -> Metadata

  func notes(documentId: UInt) async throws -> [Document.Note]
  func createNote(documentId: UInt, note: ProtoDocument.Note) async throws -> [Document.Note]
  func deleteNote(id: UInt, documentId: UInt) async throws -> [Document.Note]

  func shareLinks(documentId: UInt) async throws -> [DataModel.ShareLink]

  func trash() async throws -> [Document]
  func restoreTrash(documents: [UInt]) async throws
  func emptyTrash(documents: [UInt]) async throws

  // @TODO: Remove UIImage
  func thumbnail(document: Document) async throws -> Image?
  func thumbnailData(document: Document) async throws -> Data

  nonisolated
    func thumbnailRequest(document: Document) throws -> URLRequest

  /// The authenticated request for a document's archive, for a download task
  /// the caller runs itself (the library's background session). `version` is
  /// the `?version=` to send, `nil` when the server reports none.
  func downloadRequest(documentID: UInt, version: UInt?) throws -> URLRequest

  /// The authenticated request for a document's thumbnail, for the same
  /// session.
  func thumbnailRequest(documentID: UInt, version: UInt?) throws -> URLRequest

  // Conformers receive a full Document handle so the cache layer can use
  // Document.modified as a staleness key and Document.currentVersionID to
  // address the right server-side version row.
  func download(
    document: Document, original: Bool,
    progress: (@Sendable (Double) -> Void)?
  ) async throws -> URL

  /// The locally stored file for the document's current version, if any,
  /// without validating it against `Document.modified` and without touching
  /// the network. It may be outdated; `download` is what validates.
  func storedDownload(document: Document, original: Bool) async -> URL?

  /// The locally stored full text of the document's current version, if any,
  /// read like ``storedDownload(document:original:)``: unvalidated, without
  /// the network, and not counted as an access. A temporary store keeps no
  /// texts; with one, the text is fetched.
  func storedText(document: Document) async -> String?

  func suggestions(documentId: UInt) async throws -> Suggestions

  // MARK: Saved views

  func savedViews() async throws -> [SavedView]
  func create(savedView: ProtoSavedView) async throws -> SavedView
  func update(savedView: SavedView) async throws -> SavedView
  func delete(savedView: SavedView) async throws

  // MARK: Storage paths

  func storagePaths() async throws -> [StoragePath]
  func create(storagePath: ProtoStoragePath) async throws -> StoragePath
  func update(storagePath: StoragePath) async throws -> StoragePath
  func delete(storagePath: StoragePath) async throws

  // MARK: Custom fields

  func customFields() async throws -> [CustomField]
  func create(customField: ProtoCustomField) async throws -> CustomField

  /// Writes the name of `customField` and its type's extra data. A select field's
  /// options replace the server's, and those with an empty id are created. The data
  /// type can't change.
  func update(customField: CustomField) async throws -> CustomField

  func delete(customField: CustomField) async throws

  // MARK: Server configuration

  func serverConfiguration() async throws -> ServerConfiguration
  func remoteVersion() async throws -> RemoteVersion

  // MARK: - Share links

  func create(shareLink: ProtoShareLink) async throws -> DataModel.ShareLink
  func delete(shareLink: DataModel.ShareLink) async throws

  // MARK: Others

  func currentUser() async throws -> User
  func users() async throws -> [User]
  func groups() async throws -> [UserGroup]
  func uiSettings() async throws -> UISettings
  func update(settings: UISettingsSettings) async throws

  func task(id: UInt) async throws -> PaperlessTask?

  /// The task with the given Celery id, whether acknowledged or not, or `nil`
  /// if the server knows none.
  func task(uuid: UUID) async throws -> PaperlessTask?

  // Cap to bound decode cost on installations with many unacknowledged tasks.
  // V10 backends honor the cap server-side; V9 backends serve the full array.
  func tasks(limit: UInt) async throws -> [PaperlessTask]

  func tasks() throws -> Tasks

  func acknowledge(tasks: [UInt]) async throws

  /// The delegate the image pipeline's own `URLSession` should use, so thumbnail
  /// loads pass the same client-certificate challenges as API requests. Only for
  /// that session: it is not the API session's delegate.
  nonisolated
    var imageSessionDelegate: (any URLSessionDelegate)?
  { get }

  func supports(feature: BackendFeature) -> Bool
}

extension Repository {
  // Trampoline that supplies defaults for callers that don't need a progress
  // callback or always want the archive variant.
  //
  // Deliberately `download(document:original:)` and not
  // `download(document:original:progress:)`: default argument values don't
  // participate in witness matching, so the three-argument spelling would have
  // the same signature as the protocol requirement and become its default
  // witness — a body that calls itself. Conformers omitting the method would
  // then compile cleanly and infinitely recurse at runtime. Dropping `progress`
  // here makes the signature distinct, so it cannot satisfy the requirement and
  // the compiler keeps enforcing that every conformer implements it.
  public func download(
    document: Document, original: Bool = false
  ) async throws -> URL {
    try await download(document: document, original: original, progress: nil)
  }

  // Helper method documents with a title search
  public func documents(containsTitle title: String, limit: UInt = 10) async throws -> [Document] {
    var filter = FilterState.empty
    filter.searchText = title

    let source = try documents(filter: filter)
    return try await source.fetch(limit: limit)
  }
}

extension Repository {
  public func supports(feature: BackendFeature) -> Bool { true }

  public func documents(ids: [UInt]) async throws -> [Document] {
    try await documentsOneByOne(ids: ids)
  }

  /// Nothing to keep the text in.
  public func fetchContents(ids: [UInt]) async throws -> Set<UInt> { [] }

  public func storedText(document _: Document) async -> String? { nil }

  /// One `document(id:)` per id, for conformers without a batch request.
  public func documentsOneByOne(ids: [UInt]) async throws -> [Document] {
    var documents: [Document] = []
    for id in ids {
      try Task.checkCancellation()
      if let document = try await document(id: id) { documents.append(document) }
    }
    return documents
  }

  /// The document-search encoding this backend understands. Use it both for
  /// requests and for the rules written into saved views, so the app does not
  /// store rule types the backend has deprecated.
  public var searchApi: FilterState.SearchApi {
    supports(feature: .tantivySimpleSearch) ? .tantivy : .legacy
  }

  /// Fallback for `documentIDs(filter:)`: page the full (Tier-1) list and map
  /// ids. Correct everywhere, but pulls whole `Document` payloads to read one
  /// field — backends that can project server-side should do that instead.
  ///
  /// Not a default implementation on purpose. It is a helper conformers opt
  /// into by name, so that inheriting the expensive path is a visible choice
  /// rather than the consequence of not writing anything.
  ///
  /// Pages over a *unique* ordering for the same reason `ApiRepository` does:
  /// the result is consumed as a set, and paging a non-unique one drops ids
  /// across page boundaries — which the remote-delete reconcile then reads as
  /// deletions. The `fields=id` projection is what can't be expressed here; the
  /// ordering can.
  public func pagedDocumentIDs(filter: FilterState) async throws -> [UInt] {
    var filter = filter
    filter.sortField = .other("id")
    filter.sortOrder = .ascending
    return try await pageIDs(filter: filter)
  }

  /// Fallback for `orderedDocumentIDs(filter:)`. Same expensive full-list paging
  /// as ``pagedDocumentIDs(filter:)``, but keeps the query's own sort — the
  /// caller is writing positions, so re-sorting would corrupt them.
  ///
  /// The ordering still has to be *unique* to page safely, which the id-order
  /// variant gets for free and this one cannot: every sort field the UI offers
  /// is non-unique. `ApiRepository` adds `id` as a secondary key (except for
  /// custom field sorts, which the backend can't combine with one); a conformer
  /// paging locally has no equivalent, so it sorts the assembled result by
  /// `(sortField, id)` only insofar as the backend already did.
  public func pagedOrderedDocumentIDs(filter: FilterState) async throws -> [UInt] {
    try await pageIDs(filter: filter)
  }

  /// Fallback for `documentSyncSnapshots(filter:)`: the snapshots of the full
  /// documents, paged in id order like ``pagedDocumentIDs(filter:)``.
  public func pagedDocumentSyncSnapshots(filter: FilterState) async throws -> [DocumentSyncSnapshot]
  {
    var filter = filter
    filter.sortField = .other("id")
    filter.sortOrder = .ascending
    return try await page(filter: filter, DocumentSyncSnapshot.init)
  }

  private func pageIDs(filter: FilterState) async throws -> [UInt] {
    try await page(filter: filter, \.id)
  }

  private func page<T>(filter: FilterState, _ transform: (Document) -> T) async throws -> [T] {
    let source = try documents(filter: filter)
    var result: [T] = []
    while true {
      let batch = try await source.fetch(limit: 1000)
      if batch.isEmpty { break }
      result.append(contentsOf: batch.map(transform))
      if await source.isExhausted { break }
    }
    return result
  }
}

// - MARK: PagedSource
//
// Single abstraction for paged API resources. Both `DocumentSource` and
// `TaskSource` are typealiases for a `PagedSource` parameterised on the
// resource type, so that view models depend on one protocol shape.
public protocol PagedSource<Element>: Actor {
  associatedtype Element: Sendable
  func fetch(limit: UInt) async throws -> [Element]
  var isExhausted: Bool { get async }
  // Total number of items the server reports. `nil` until the first fetch
  // completes — and remains `nil` for sources with no notion of a server-side
  // total (e.g. unpaginated V9 task listings before the one-shot fetch).
  var totalCount: UInt? { get async }
}

public typealias DocumentSource = PagedSource<Document>
public typealias TaskSource = PagedSource<PaperlessTask>

public actor InMemoryTaskSource: PagedSource {
  public typealias Element = PaperlessTask

  private let initialCount: UInt
  private var remaining: [PaperlessTask]

  public init(_ tasks: [PaperlessTask]) {
    initialCount = UInt(tasks.count)
    remaining = tasks
  }

  public func fetch(limit: UInt) async -> [PaperlessTask] {
    let take = Int(min(UInt(remaining.count), limit))
    let head = Array(remaining.prefix(take))
    remaining.removeFirst(take)
    return head
  }

  public var isExhausted: Bool { remaining.isEmpty }
  public var totalCount: UInt? { initialCount }
}

// Type-erased TaskSource. Lets a single conformer return one of several
// concrete `PagedSource` actors without exposing existentials at the
// protocol boundary — `Repository.Tasks` can then be a single named
// associated type. Used by `ApiRepository.tasks()` to wrap either
// `ApiPagedSource<ApiTaskV10, PaperlessTask>` (V10+ envelope) or
// `ApiTaskSourceV9` (V9 fallback) into the same return type.
//
// The erasure exists *only* to reconcile those two shapes. Once support for
// the V9 task shape is dropped, `tasks()` has a single concrete return type
// and this type can go away — `Repository.Tasks` would just name it directly,
// the way `Documents` already does.
public actor AnyTaskSource: PagedSource {
  public typealias Element = PaperlessTask

  private let _fetch: @Sendable (UInt) async throws -> [PaperlessTask]
  private let _isExhausted: @Sendable () async -> Bool
  private let _totalCount: @Sendable () async -> UInt?

  public init<S: PagedSource>(_ source: S) where S.Element == PaperlessTask {
    _fetch = { limit in try await source.fetch(limit: limit) }
    _isExhausted = { await source.isExhausted }
    _totalCount = { await source.totalCount }
  }

  public func fetch(limit: UInt) async throws -> [PaperlessTask] {
    try await _fetch(limit)
  }

  public var isExhausted: Bool {
    get async { await _isExhausted() }
  }

  public var totalCount: UInt? {
    get async { await _totalCount() }
  }
}
