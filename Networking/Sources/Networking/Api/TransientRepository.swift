import Common
import DataModel
import Foundation
import PDFKit
import SwiftUI
import os

@MainActor
public class TransientRepository {
  private var documents: [UInt: Document]
  private var tags: [UInt: Tag]
  private var documentTypes: [UInt: DocumentType]
  private var correspondents: [UInt: Correspondent]
  private var storagePaths: [UInt: StoragePath]
  private var storedTasks: [PaperlessTask]
  private var users: [User]
  private var groups: [UserGroup]
  private var savedViews: [UInt: SavedView]
  private var trashedDocuments: [UInt: Document]
  private var documentPDFData: [UInt: Data]
  private var documentThumbnailData: [UInt: Data]

  private var notesByDocument: [UInt: [Document.Note]]

  private var customFields: [UInt: CustomField]

  private var suggestionsByDocument: [UInt: Suggestions]

  private var shareLinks: [UInt: DataModel.ShareLink]

  private var permissions: UserPermissions = .full
  private var settings: UISettingsSettings = .init()

  private var nextId: UInt = 1
  private var currentLoggedInUser: User?

  /// Runs before a read or a custom field update is answered, with the name of the
  /// request. Tests use it to stall or record the "network" traffic of a sync.
  public var onRequest: (@Sendable (String) async -> Void)?

  /// When set, ``documentIDs(filter:)`` ignores the filter and pages the ids by
  /// offset, one request per page against the documents of that moment, as the
  /// API does.
  public var documentIDPageSize: Int?

  /// When set, ``documentSyncSnapshots(filter:)`` throws it.
  public var documentSyncSnapshotsError: (any Error)?

  /// When set, ``documents(modifiedAfter:)`` throws it.
  public var modifiedAfterError: (any Error)?

  /// When set, ``documents(ids:)`` throws it.
  public var documentsByIDError: (any Error)?

  /// Answers ``fetchContents(ids:)``; without it nothing is kept.
  public var onFetchContents: (@Sendable ([UInt]) async throws -> Set<UInt>)?

  public init() {
    documents = [:]
    tags = [:]
    documentTypes = [:]
    correspondents = [:]
    storagePaths = [:]
    storedTasks = []
    users = []
    groups = []
    savedViews = [:]
    customFields = [:]
    notesByDocument = [:]
    suggestionsByDocument = [:]
    shareLinks = [:]
    trashedDocuments = [:]
    documentPDFData = [:]
    documentThumbnailData = [:]
  }

  private func generateId() -> UInt {
    defer { nextId += 1 }
    return nextId
  }

  // MARK: - User Management

  /// Adds a user to the repository's user list
  public func addUser(_ user: User) {
    users.append(user)
  }

  /// Adds a group to the repository's group list
  public func addGroup(_ group: UserGroup) {
    groups.append(group)
  }

  /// Logs in a user by ID. The user must exist in the repository's user list.
  /// - Parameter userId: The ID of the user to log in
  /// - Throws: RepositoryError.userNotFound if the user doesn't exist
  public func login(userId: UInt) throws {
    guard let user = users.first(where: { $0.id == userId }) else {
      throw RepositoryError.userNotFound
    }
    currentLoggedInUser = user
  }

  /// Logs in a user by username. The user must exist in the repository's user list.
  /// - Parameter username: The username of the user to log in
  /// - Throws: RepositoryError.userNotFound if the user doesn't exist
  public func login(username: String) throws {
    guard let user = users.first(where: { $0.username == username }) else {
      throw RepositoryError.userNotFound
    }
    currentLoggedInUser = user
  }

  /// Logs out the current user
  public func logout() {
    currentLoggedInUser = nil
  }

  public func set(permissions: UserPermissions) {
    self.permissions = permissions
  }

  public func set(
    permissionTo op: UserPermissions.Operation, for resource: UserPermissions.Resource,
    to value: Bool
  ) {
    permissions.set(op, to: value, for: resource)
  }

  /// Creates a document and associates PDF content from a remote URL.
  /// The filename is derived from the URL path.
  public func create(document: ProtoDocument, url: URL) async throws {
    let documentId = generateId()
    let newDoc = Document(
      id: documentId,
      title: document.title,
      asn: document.asn,
      documentType: document.documentType,
      correspondent: document.correspondent,
      created: document.created ?? .now,
      tags: document.tags,
      added: .now,
      modified: .now,
      storagePath: document.storagePath
    )
    documents[documentId] = newDoc

    let request = URLRequest(url: url)
    let (data, _) = try await URLSession.shared.getData(for: request)
    documentPDFData[documentId] = data
    if let pdf = PDFDocument(data: data),
      let thumbnailData = pdf.thumbnailPNGData()
    {
      documentThumbnailData[documentId] = thumbnailData
    }
  }
}

// MARK: - Repository Conformance

extension TransientRepository: Repository {
  // MARK: - Documents

  /// Puts the whole document in place, adding it if it's new.
  @discardableResult
  public func update(document: Document) async throws -> Document {
    documents[document.id] = document
    return document
  }

  public func update(
    document: Document, changing fields: Set<WritableDocumentField>, removingInboxTags: Bool
  ) async throws -> Document {
    await onRequest?("updateDocument")
    guard var stored = documents[document.id] else {
      throw RequestError.unexpectedStatusCode(code: .notFound, body: Data())
    }
    stored.copy(fields, from: document)
    if removingInboxTags {
      stored.tags.removeAll { tags[$0]?.isInboxTag == true }
    }
    documents[document.id] = stored
    return stored
  }

  public func removeInboxTags(documentID: UInt) async throws -> Document {
    guard var document = documents[documentID] else {
      throw RequestError.unexpectedStatusCode(code: .notFound, body: Data())
    }
    document.tags.removeAll { tags[$0]?.isInboxTag == true }
    documents[documentID] = document
    return document
  }

  public func document(id: UInt) async throws -> Document? {
    documents[id]
  }

  public func documents(ids: [UInt]) async throws -> [Document] {
    let found = ids.compactMap { documents[$0] }
    // After the read: a test stalling here holds an answer taken before
    // whatever it does meanwhile.
    await onRequest?("documentsByID")
    if let documentsByIDError { throw documentsByIDError }
    return found
  }

  public func document(asn: UInt) async throws -> Document? {
    documents.first(where: { $0.value.asn == asn })?.value
  }

  public func documents(filter: FilterState) throws -> TransientDocumentSource {
    let filteredDocs = documents.values.filter { doc in
      if !filter.searchText.isEmpty {
        return doc.title.localizedCaseInsensitiveContains(filter.searchText)
      }
      return true
    }.sorted { $0.id < $1.id }
    let onRequest = onRequest
    return TransientDocumentSource(sequence: filteredDocs) { await onRequest?("fetch") }
  }

  /// Every document, in id order: the fixture applies neither the bound nor
  /// the ordering.
  public func documents(modifiedAfter _: Date) throws -> TransientDocumentSource {
    if let modifiedAfterError { throw modifiedAfterError }
    return try documents(filter: .empty)
  }

  // In-memory fixture: paging the full list is the cheap path here.
  public func documentIDs(filter: FilterState) async throws -> [UInt] {
    guard let pageSize = documentIDPageSize else {
      return try await pagedDocumentIDs(filter: filter)
    }
    var ids: [UInt] = []
    while true {
      await onRequest?("documentIDs")
      let page = documents.keys.sorted().dropFirst(ids.count).prefix(pageSize)
      ids.append(contentsOf: page)
      if page.count < pageSize { break }
    }
    return ids
  }

  public func orderedDocumentIDs(filter: FilterState) async throws -> [UInt] {
    try await pagedOrderedDocumentIDs(filter: filter)
  }

  public func documentSyncSnapshots(filter: FilterState) async throws -> [DocumentSyncSnapshot] {
    await onRequest?("documentSyncSnapshots")
    if let documentSyncSnapshotsError { throw documentSyncSnapshotsError }
    return try await pagedDocumentSyncSnapshots(filter: filter)
  }

  public func trash() async throws -> [Document] {
    trashedDocuments.values.sorted { $0.id < $1.id }
  }

  public func restoreTrash(documents: [UInt]) async throws {
    for id in documents {
      if let doc = trashedDocuments.removeValue(forKey: id) {
        self.documents[id] = doc
      }
    }
  }

  public func emptyTrash(documents: [UInt]) async throws {
    for id in documents {
      trashedDocuments.removeValue(forKey: id)
    }
  }

  public func allDocuments() -> [Document] {
    documents.values.sorted { $0.id < $1.id }
  }

  public func nextAsn() async throws -> UInt {
    (documents.compactMap(\.value.asn).max() ?? 0) + 1
  }

  public func delete(document: Document) async throws {
    if let existing = documents.removeValue(forKey: document.id) {
      trashedDocuments[existing.id] = existing
      documentPDFData.removeValue(forKey: existing.id)
      documentThumbnailData.removeValue(forKey: existing.id)
    }
  }

  /// Creates the document at once; no task consumes it.
  public func upload(
    document: ProtoDocument, file: URL, filename: String,
    progress _: (@Sendable (Int64, Int64) -> Void)?
  ) async throws -> UUID? {
    try await create(document: document, file: file, filename: filename)
    return nil
  }

  public func uploadRequest(
    document _: ProtoDocument, file _: URL, filename _: String, body _: URL
  ) async throws -> URLRequest? { nil }

  public func documentID(checksum _: String) async throws -> UInt? { nil }

  public func create(document: ProtoDocument, file _: URL, filename _: String) async throws {
    let id = generateId()
    let newDoc = Document(
      id: id,
      title: document.title,
      asn: document.asn,
      documentType: document.documentType,
      correspondent: document.correspondent,
      created: document.created ?? .now,
      tags: document.tags,
      added: .now,
      modified: .now,
      storagePath: document.storagePath
    )
    documents[id] = newDoc
  }

  // MARK: - Tags

  public func tag(id: UInt) async throws -> Tag? {
    tags[id]
  }

  public func tags() async throws -> [Tag] {
    tags.map(\.value)
  }

  public func create(tag: ProtoTag) async throws -> Tag {
    let id = generateId()
    let newTag = Tag(
      id: id,
      isInboxTag: tag.isInboxTag,
      name: tag.name,
      slug: tag.name.lowercased(),
      color: tag.color,
      match: tag.match,
      matchingAlgorithm: tag.matchingAlgorithm,
      isInsensitive: tag.isInsensitive
    )
    tags[id] = newTag
    return newTag
  }

  public func update(tag: Tag) async throws -> Tag {
    tags[tag.id] = tag
    return tag
  }

  public func delete(tag: Tag) async throws {
    tags.removeValue(forKey: tag.id)
  }

  // MARK: - Correspondents

  public func correspondent(id: UInt) async throws -> Correspondent? {
    correspondents[id]
  }

  public func correspondents() async throws -> [Correspondent] {
    correspondents.map(\.value)
  }

  public func create(correspondent: ProtoCorrespondent) async throws -> Correspondent {
    let id = generateId()
    let newCorrespondent = Correspondent(
      id: id,
      name: correspondent.name,
      slug: correspondent.name.lowercased(),
      matchingAlgorithm: correspondent.matchingAlgorithm,
      match: correspondent.match,
      isInsensitive: correspondent.isInsensitive
    )
    correspondents[id] = newCorrespondent
    return newCorrespondent
  }

  public func update(correspondent: Correspondent) async throws -> Correspondent {
    correspondents[correspondent.id] = correspondent
    return correspondent
  }

  public func delete(correspondent: Correspondent) async throws {
    correspondents.removeValue(forKey: correspondent.id)
  }

  // MARK: - Document Types

  public func documentType(id: UInt) async throws -> DocumentType? {
    documentTypes[id]
  }

  public func create(documentType: ProtoDocumentType) async throws -> DocumentType {
    let id = generateId()
    let newDocumentType = DocumentType(
      id: id,
      name: documentType.name,
      slug: documentType.name.lowercased(),
      match: documentType.match,
      matchingAlgorithm: documentType.matchingAlgorithm,
      isInsensitive: documentType.isInsensitive
    )
    documentTypes[id] = newDocumentType
    return newDocumentType
  }

  public func update(documentType: DocumentType) async throws -> DocumentType {
    documentTypes[documentType.id] = documentType
    return documentType
  }

  public func delete(documentType: DocumentType) async throws {
    documentTypes.removeValue(forKey: documentType.id)
  }

  public func documentTypes() async throws -> [DocumentType] {
    documentTypes.map(\.value)
  }

  // MARK: - Storage Paths

  public func storagePaths() async throws -> [StoragePath] {
    storagePaths.map(\.value)
  }

  public func create(storagePath: ProtoStoragePath) async throws -> StoragePath {
    let id = generateId()
    let newStoragePath = StoragePath(
      id: id,
      name: storagePath.name,
      path: storagePath.path,
      slug: storagePath.name.lowercased(),
      matchingAlgorithm: storagePath.matchingAlgorithm,
      match: storagePath.match,
      isInsensitive: storagePath.isInsensitive
    )
    storagePaths[id] = newStoragePath
    return newStoragePath
  }

  public func update(storagePath: StoragePath) async throws -> StoragePath {
    storagePaths[storagePath.id] = storagePath
    return storagePath
  }

  public func delete(storagePath: StoragePath) async throws {
    storagePaths.removeValue(forKey: storagePath.id)
  }

  // MARK: - Saved Views

  public func savedViews() async throws -> [SavedView] {
    savedViews.map(\.value)
  }

  public func create(savedView: ProtoSavedView) async throws -> SavedView {
    let id = generateId()
    let newSavedView = SavedView(
      id: id,
      name: savedView.name,
      showOnDashboard: savedView.showOnDashboard,
      showInSidebar: savedView.showInSidebar,
      sortField: savedView.sortField,
      sortOrder: savedView.sortOrder,
      filterRules: savedView.filterRules
    )
    savedViews[id] = newSavedView
    return newSavedView
  }

  public func update(savedView: SavedView) async throws -> SavedView {
    savedViews[savedView.id] = savedView
    return savedView
  }

  public func delete(savedView: SavedView) async throws {
    savedViews.removeValue(forKey: savedView.id)
  }

  // MARK: - Users and Groups

  public func currentUser() async throws -> User {
    if let currentLoggedInUser {
      return currentLoggedInUser
    }
    throw RepositoryError.noUserLoggedIn
  }

  public func users() async throws -> [User] {
    users
  }

  public func groups() async throws -> [UserGroup] {
    groups
  }

  // MARK: - Tasks

  public func tasks(limit: UInt) async throws -> [PaperlessTask] {
    Array(storedTasks.prefix(Int(limit)))
  }

  public func tasks() throws -> InMemoryTaskSource {
    InMemoryTaskSource(storedTasks)
  }

  public func task(id: UInt) async throws -> PaperlessTask? {
    storedTasks.first { $0.id == id }
  }

  public func task(uuid: UUID) async throws -> PaperlessTask? {
    storedTasks.first { $0.taskId == uuid }
  }

  public func acknowledge(tasks ids: [UInt]) async throws {
    for id in ids {
      if let index = storedTasks.firstIndex(where: { $0.id == id }) {
        var task = storedTasks[index]
        task.acknowledged = true
        storedTasks[index] = task
      }
    }
  }

  // MARK: - Custom fields

  public func customFields() async throws -> [CustomField] {
    customFields.map(\.value)
  }

  public func create(customField: ProtoCustomField) async throws -> CustomField {
    let id = generateId()
    let field = CustomField(
      id: id, name: customField.name, dataType: customField.dataType,
      extraData: withOptionIDs(customField.extraData))
    customFields[id] = field
    return field
  }

  public func update(customField: CustomField) async throws -> CustomField {
    var field = customField
    // An update can't change the data type.
    field.dataType = customFields[field.id]?.dataType ?? field.dataType
    field.extraData = withOptionIDs(field.extraData)
    customFields[field.id] = field
    await onRequest?("customField")
    return field
  }

  public func delete(customField: CustomField) async throws {
    customFields.removeValue(forKey: customField.id)
  }

  /// Gives new select options an id, as the server does.
  private func withOptionIDs(_ extraData: CustomFieldExtraData) -> CustomFieldExtraData {
    var extraData = extraData
    for index in extraData.selectOptions.indices
    where extraData.selectOptions[index].id.isEmpty {
      extraData.selectOptions[index].id = "option-\(generateId())"
    }
    return extraData
  }

  // MARK: - Server Configuration

  public func serverConfiguration() async throws -> ServerConfiguration {
    ServerConfiguration(id: 1, barcodeAsnPrefix: nil)
  }

  public func remoteVersion() async throws -> RemoteVersion {
    RemoteVersion(version: Version(1, 2, 3), updateAvailable: true)
  }

  // This is not part of the `Repository` protocol, but it's useful for testing
  public func add(customField: CustomField) async throws -> CustomField {
    customFields[customField.id] = customField
    return customField
  }

  // MARK: - Document Operations

  public func metadata(documentId _: UInt) async throws -> Metadata {
    await onRequest?("metadata")
    return Metadata(
      originalChecksum: "transient-checksum",
      originalSize: 0,
      originalMimeType: "application/pdf",
      mediaFilename: "transient/document.pdf",
      hasArchiveVersion: false,
      originalMetadata: [],
      archiveChecksum: nil,
      archiveMediaFilename: nil,
      originalFilename: "document.pdf",
      archiveSize: nil,
      archiveMetadata: [],
      lang: "en"
    )
  }

  public func fetchContents(ids: [UInt]) async throws -> Set<UInt> {
    try await onFetchContents?(ids) ?? []
  }

  public func notes(documentId: UInt) async throws -> [Document.Note] {
    await onRequest?("notes")
    return notesByDocument[documentId, default: []]
  }

  public func createNote(documentId: UInt, note: ProtoDocument.Note) async throws -> [Document
    .Note]
  {
    guard let document = documents[documentId] else {
      throw RepositoryError.documentNotFound
    }

    // Get higest note id and increment it
    let values = notesByDocument.flatMap { $0.value.map(\.id) }
    let nextId = values.max() ?? 0 + 1
    let newNote = Document.Note(id: nextId, note: note.note, created: .now, format: note.format)
    notesByDocument[documentId, default: []].append(newNote)
    documents[documentId] = document
    return notesByDocument[documentId, default: []]
  }

  public func deleteNote(id: UInt, documentId: UInt) async throws -> [Document.Note] {
    guard documents[documentId] != nil else {
      throw RepositoryError.documentNotFound
    }

    guard var notes = notesByDocument[documentId] else {
      return []
    }

    notes = notes.filter { $0.id != id }

    notesByDocument[documentId] = notes

    return notes
  }

  public func storedDownload(document _: Document, original _: Bool) async -> URL? { nil }

  public func download(
    document: Document, original: Bool = false,
    progress: (@Sendable (Double) -> Void)? = nil
  )
    async throws -> URL
  {
    // Simulate download progress
    for i in 1...10 {
      try await Task.sleep(for: .seconds(0.1))
      progress?(Double(i) / 10.0)
    }

    guard let data = documentPDFData[document.id] else {
      throw RepositoryError.documentNotFound
    }
    let outputURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("transient-\(document.id)")
      .appendingPathExtension("pdf")
    try data.write(to: outputURL, options: .atomic)
    return outputURL
  }

  public func thumbnail(document: Document) async throws -> Image? {
    let data = try await thumbnailData(document: document)
    let image = Image(data: data)
    return image
  }

  public func thumbnailData(document: Document) async throws -> Data {
    if let thumbnailData = documentThumbnailData[document.id] {
      return thumbnailData
    }

    if let pdfData = documentPDFData[document.id],
      let pdf = PDFDocument(data: pdfData),
      let thumbnailData = pdf.thumbnailPNGData()
    {
      documentThumbnailData[document.id] = thumbnailData
      return thumbnailData
    }

    let request = URLRequest(
      url: URL(string: "https://picsum.photos/id/\(document.id + 100)/1500/1000")!)

    do {
      let (data, _) = try await URLSession.shared.getData(for: request)

      return data
    } catch {
      Logger.networking.error("Unable to get preview document thumbnail (somehow): \(error)")
      throw error
    }
  }

  public nonisolated
    func thumbnailRequest(document: Document) throws -> URLRequest
  {
    URLRequest(url: URL(string: "https://picsum.photos/id/\(document.id + 100)/1500/1000")!)
  }

  public func downloadRequest(documentID: UInt, version _: UInt?) throws -> URLRequest {
    URLRequest(url: URL(string: "https://example.com/documents/\(documentID)/download/")!)
  }

  public func thumbnailRequest(documentID: UInt, version _: UInt?) throws -> URLRequest {
    URLRequest(url: URL(string: "https://example.com/documents/\(documentID)/thumb/")!)
  }

  public func uiSettings() async throws -> UISettings {
    try await UISettings(
      user: currentUser(),
      settings: settings,
      permissions: permissions
    )
  }

  public func update(settings: UISettingsSettings) async throws {
    self.settings = settings
  }

  public nonisolated
    var imageSessionDelegate: (any URLSessionDelegate)?
  { nil }

  public func setSuggestions(_ suggestions: Suggestions, for documentId: UInt) {
    suggestionsByDocument[documentId] = suggestions
  }

  public func suggestions(documentId: UInt) async throws -> Suggestions {
    suggestionsByDocument[documentId] ?? Suggestions()
  }

  // MARK: - Share links

  public func shareLinks(documentId: UInt) async throws -> [DataModel.ShareLink] {
    shareLinks.values.filter { $0.document == documentId }.sorted(by: { $0.id < $1.id })
  }

  public func create(shareLink: ProtoShareLink) async throws -> DataModel.ShareLink {
    let id = generateId()
    let newShareLink = DataModel.ShareLink(
      id: id,
      created: .now,
      expiration: shareLink.expiration,
      slug: "share-\(id)",
      document: shareLink.document,
      fileVersion: shareLink.fileVersion
    )
    shareLinks[id] = newShareLink
    return newShareLink
  }

  public func delete(shareLink: DataModel.ShareLink) async throws {
    shareLinks.removeValue(forKey: shareLink.id)
  }
}

// MARK: - Support Types

public enum RepositoryError: Error {
  case documentNotFound
  case noUserLoggedIn
  case userNotFound
}

public actor TransientDocumentSource: PagedSource {
  public typealias Element = Document
  public typealias DocumentSequence = [Document]

  var sequence: DocumentSequence
  private let onFetch: (@Sendable () async -> Void)?

  public init(sequence: DocumentSequence, onFetch: (@Sendable () async -> Void)? = nil) {
    self.sequence = sequence
    self.onFetch = onFetch
  }

  public func fetch(limit: UInt) async -> [Document] {
    await onFetch?()
    return Array(sequence.prefix(Int(limit)))
  }

  public var isExhausted: Bool { true }
  public var totalCount: UInt? { UInt(sequence.count) }
}
