//
//  PreviewRepository.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 26.03.23.
//

import Common
import DataModel
import GameplayKit
import SwiftUI
import os

public actor PreviewDocumentSource: PagedSource {
  public typealias Element = Document
  public typealias DocumentSequence = [Document]

  public var sequence: DocumentSequence

  /// Serve this many documents as the first page, then fail the next fetch as a
  /// dropped connection. `nil` serves everything in one page.
  private let failAfter: Int?
  private var servedFirstPage = false

  public init(sequence: DocumentSequence, failAfter: Int? = nil) {
    self.sequence = sequence
    self.failAfter = failAfter
  }

  public func fetch(limit: UInt) async throws -> [Document] {
    guard let failAfter else {
      return Array(sequence.prefix(Int(limit)))
    }
    guard !servedFirstPage else {
      throw RequestError.connectivity(
        code: .networkConnectionLost, kind: .connectionLost,
        detail: "The network connection was lost.")
    }
    servedFirstPage = true
    return Array(sequence.prefix(min(Int(limit), failAfter)))
  }

  public var isExhausted: Bool { failAfter == nil }
  public var totalCount: UInt? { UInt(sequence.count) }
}

struct SeededGenerator: RandomNumberGenerator {
  let seed: UInt64
  private let generator: GKMersenneTwisterRandomSource

  init(seed: UInt64 = 0) {
    self.seed = seed
    generator = GKMersenneTwisterRandomSource(seed: seed)
  }

  mutating func next() -> UInt64 {
    let next1 = UInt64(bitPattern: Int64(generator.nextInt()))
    let next2 = UInt64(bitPattern: Int64(generator.nextInt()))
    return next1 ^ (next2 << 32)
  }
}

@MainActor
public class PreviewRepository: Repository {
  private var documents: [UInt: Document]
  private let tags: [UInt: Tag]
  private let documentTypes: [UInt: DocumentType]
  private let correspondents: [UInt: Correspondent]
  private let storagePaths: [UInt: StoragePath]
  private let storedTasks: [PaperlessTask]
  private let users: [User]
  private let groups: [UserGroup]
  private var notesByDocument: [UInt: [Document.Note]]

  private let downloadDelay: Double
  private let failDocumentsAfter: Int?

  /// - Parameter failDocumentsAfter: Page documents out this many at a time and
  ///   fail every document source's second page, so a query fill stops short
  ///   with a truncated cache. `nil` serves every document in one page.
  public init(downloadDelay: Double = 0.0, failDocumentsAfter: Int? = nil) {
    self.downloadDelay = downloadDelay
    self.failDocumentsAfter = failDocumentsAfter

    let users = [
      User(id: 1, isSuperUser: true, username: "superperson"),
      User(id: 2, isSuperUser: false, username: "joeschmoe"),
    ]

    let groups = [
      UserGroup(id: 1, name: "Crew"),
      UserGroup(id: 2, name: "Staff"),
    ]

    let tags = [Tag]([
      .init(
        id: 1, isInboxTag: true, name: "Inbox", slug: "inbox", color: Color.purple.hex, match: "",
        matchingAlgorithm: .auto, isInsensitive: true),
      .init(
        id: 2, isInboxTag: false, name: "Bank", slug: "bank", color: Color.blue.hex, match: "",
        matchingAlgorithm: .auto, isInsensitive: true),
      .init(
        id: 3, isInboxTag: false, name: "Travel Document", slug: "traveldoc",
        color: Color.green.hex, match: "", matchingAlgorithm: .auto, isInsensitive: true),
      .init(
        id: 4, isInboxTag: false, name: "Important", slug: "important", color: Color.red.hex,
        match: "", matchingAlgorithm: .auto, isInsensitive: true),
      .init(
        id: 5, isInboxTag: false, name: "Book", slug: "book", color: Color.yellow.hex, match: "",
        matchingAlgorithm: .auto, isInsensitive: true),
      .init(
        id: 6, isInboxTag: false,
        name: "I am a very long tag name that will not fit in most places in the UI",
        slug: "very_long", color: Color.red.hex, match: "", matchingAlgorithm: .auto,
        isInsensitive: true),
    ]).reduce(into: [UInt: Tag]()) {
      $0[$1.id] = $1
    }

    let correspondents = [Correspondent]([
      .init(
        id: 1, documentCount: 2, name: "McMillan", slug: "mcmillan", matchingAlgorithm: .auto,
        match: "", isInsensitive: true),
      .init(
        id: 2, documentCount: 21, name: "Credit Suisse", slug: "cs", matchingAlgorithm: .auto,
        match: "", isInsensitive: true),
      .init(
        id: 3, documentCount: 66, name: "UBS", slug: "ubs", matchingAlgorithm: .auto, match: "",
        isInsensitive: true),
      .init(
        id: 4, documentCount: 4, name: "Home", slug: "home", matchingAlgorithm: .auto, match: "",
        isInsensitive: true),
    ]).reduce(into: [UInt: Correspondent]()) {
      $0[$1.id] = $1
    }

    let documentTypes = [DocumentType]([
      .init(
        id: 1, name: "Letter", slug: "letter", match: "", matchingAlgorithm: .none,
        isInsensitive: false),
      .init(
        id: 2, name: "Invoice", slug: "invoice", match: "", matchingAlgorithm: .none,
        isInsensitive: false),
      .init(
        id: 3, name: "Receipt", slug: "receipt", match: "", matchingAlgorithm: .none,
        isInsensitive: false),
      .init(
        id: 4, name: "Bank Statement", slug: "bank-statement", match: "", matchingAlgorithm: .none,
        isInsensitive: false),
    ]).reduce(into: [UInt: DocumentType]()) {
      $0[$1.id] = $1
    }

    let storagePaths = [StoragePath]([
      .init(
        id: 1, name: "Path A", path: "aaa", slug: "path_a", matchingAlgorithm: .auto, match: "",
        isInsensitive: true),
      .init(
        id: 2, name: "Path B", path: "bbb", slug: "path_b", matchingAlgorithm: .auto, match: "",
        isInsensitive: true),
    ]).reduce(into: [UInt: StoragePath]()) {
      $0[$1.id] = $1
    }

    var documents: [UInt: Document] = [:]

    var generator = SeededGenerator(seed: 43)

    let dt = { () -> UInt? in
      if Float.random(in: 0..<1.0, using: &generator) < 0.2 {
        return nil
      }
      return documentTypes.map(\.value.id).sorted().randomElement(using: &generator)
    }

    let corr = { () -> UInt? in
      if Float.random(in: 0..<1.0, using: &generator) < 0.2 {
        return nil
      }
      //            return UInt(self.correspondents.count)
      //            return UInt(Int.random(in: 1..<self.correspondents.count + 1, using: &generator))
      return correspondents.map(\.value.id).sorted().randomElement(using: &generator)
    }

    let t = { () -> [UInt] in
      var result: Set<UInt> = []
      for _ in 0..<Int.random(in: 0..<4, using: &generator) {
        if let id = tags.map(\.value.id).sorted().randomElement(using: &generator) {
          result.insert(id)
        }
      }
      return result.map { $0 }
    }

    let p = { () -> UInt? in
      if Float.random(in: 0..<1.0, using: &generator) < 0.2 {
        return nil
      }
      return storagePaths.map(\.value.id).sorted().randomElement(using: &generator)
    }

    let o = { () -> Owner in
      if Float.random(in: 0..<1.0, using: &generator) < 0.5 {
        return .none
      }
      let user = users.map(\.id).sorted().randomElement(using: &generator)
      return user.map { .user($0) } ?? .none
    }

    var maxAsn: UInt = 0
    let asn = { () -> UInt? in
      if Float.random(in: 0..<1.0, using: &generator) < 0.5 {
        return nil
      }
      maxAsn += 1
      return maxAsn
    }

    for i in 0..<30 {
      documents[UInt(i)] = .init(
        id: UInt(i),
        title: "Document \(i + 1)",
        asn: asn(),
        documentType: dt(),
        correspondent: corr(),
        created: .now,
        tags: t(),
        added: .now,
        modified: .now,
        storagePath: p(),
        owner: o())
    }

    documents[2]?.title = "I am a very long document title that will not."

    self.documents = documents
    self.correspondents = correspondents
    self.tags = tags
    self.documentTypes = documentTypes
    self.storagePaths = storagePaths
    self.users = users
    self.groups = groups

    storedTasks = [
      PaperlessTask(
        id: 2748,
        taskId: UUID(uuidString: "ef16d8fb-c495-4850-92b8-73a64109674e")!,
        taskFileName: "2021-05-04--Letter_Vorläufiger Bescheid Promotion__DOCT.pdf",
        dateCreated: Calendar.current.date(
          from: DateComponents(year: 2023, month: 12, day: 4, hour: 9, minute: 10, second: 24))!,
        dateDone: Calendar.current.date(
          from: DateComponents(year: 2023, month: 12, day: 4, hour: 9, minute: 10, second: 24))!,
        type: "file",
        status: .SUCCESS,
        result: "Success. New document id 2232 created",
        acknowledged: false,
        relatedDocument: "22"
      ),
      PaperlessTask(
        id: 2749,
        taskId: UUID(uuidString: "ef16d8fb-c495-4850-92b8-73a64109674e")!,
        taskFileName: nil,
        dateCreated: Calendar.current.date(
          from: DateComponents(year: 2023, month: 12, day: 4, hour: 9, minute: 10, second: 24))!,
        dateDone: nil,
        type: "file",
        status: .SUCCESS,
        result: "Success. New document id 2232 created",
        acknowledged: false,
        relatedDocument: "1999991"
      ),
      PaperlessTask(
        id: 2750,
        taskId: UUID(uuidString: "ef16d8fb-c495-4850-92b8-73a64109674e")!,
        taskFileName:
          "2022-12-22--Statement_ELSTER - ESt unbeschränkt (ESt 1 A) - Einkommensteuererklärung unbeschränkte SteSteuer__Steuer.pdf",
        dateCreated: Calendar.current.date(
          from: DateComponents(year: 2023, month: 12, day: 4, hour: 9, minute: 10, second: 24))!,
        dateDone: nil,
        type: ".file",
        status: .FAILURE,
        result:
          "2024-04-30 ING Ertragsabrechnung_20240430.pdf.pdf: Not consuming 2024-04-30 ING Ertragsabrechnung_20240430.pdf.pdf: It is a duplicate of Ertragsabrechnung_20240430.pdf (#2488)",
        acknowledged: false,
        relatedDocument: nil
      ),
    ]

    notesByDocument = [:]
  }

  public func nextAsn() async -> UInt {
    (documents.compactMap(\.value.asn).max() ?? 0) + 1
  }

  public func update(
    document: Document, changing _: Set<WritableDocumentField>, removingInboxTags _: Bool
  ) async throws -> Document { document }
  public func removeInboxTags(documentID: UInt) async throws -> Document {
    guard var document = documents[documentID] else {
      throw RequestError.unexpectedStatusCode(code: .notFound, body: Data())
    }
    document.tags.removeAll { tags[$0]?.isInboxTag == true }
    documents[documentID] = document
    return document
  }
  public func delete(document _: Document) async throws {}
  public func create(document _: ProtoDocument, file _: URL, filename _: String) async throws {}
  public func upload(
    document _: ProtoDocument, file _: URL, filename _: String,
    progress _: (@Sendable (Int64, Int64) -> Void)?
  ) async throws -> UUID? { nil }
  public func uploadRequest(
    document _: ProtoDocument, file _: URL, filename _: String, body _: URL
  ) async throws -> URLRequest? { nil }
  public func documentID(checksum _: String) async throws -> UInt? { nil }

  public func storedDownload(document _: Document, original _: Bool) async -> URL? { nil }

  public func download(
    document _: Document, original _: Bool = false,
    progress: (@Sendable (Double) -> Void)? = nil
  )
    async throws -> URL
  {
    var elapsed = 0.0
    for i in 1...10 {
      try? await Task.sleep(for: .seconds(downloadDelay / 10.0))
      elapsed = Double(i) / 10.0 * downloadDelay
      progress?(elapsed)
    }
    guard let url = Bundle.main.url(forResource: "demo2", withExtension: "pdf") else {
      throw RepositoryError.documentNotFound
    }
    return url
  }

  public func tag(id: UInt) async -> Tag? { tags[id] }
  public func create(tag _: ProtoTag) async throws -> Tag { throw NotImplemented() }
  public func update(tag: Tag) async throws -> Tag { tag }
  public func delete(tag _: Tag) async throws {}

  public func tags() async -> [Tag] { tags.map(\.value) }

  public func correspondent(id: UInt) async -> Correspondent? { correspondents[id] }
  public func create(correspondent _: ProtoCorrespondent) async throws -> Correspondent {
    throw NotImplemented()
  }
  public func update(correspondent _: Correspondent) async throws -> Correspondent {
    throw NotImplemented()
  }
  public func delete(correspondent _: Correspondent) async throws {}
  public func correspondents() async -> [Correspondent] { correspondents.map(\.value) }

  public func documentType(id: UInt) async -> DocumentType? { documentTypes[id] }
  public func create(documentType _: ProtoDocumentType) async throws -> DocumentType {
    throw NotImplemented()
  }
  public func update(documentType _: DocumentType) async throws -> DocumentType {
    throw NotImplemented()
  }
  public func delete(documentType _: DocumentType) async throws {}
  public func documentTypes() async -> [DocumentType] { documentTypes.map(\.value) }

  public func document(id: UInt) async -> Document? { documents[id] }

  public func document(asn: UInt) async -> Document? {
    documents.first(where: { $0.value.asn == asn })?.value
  }

  public func metadata(documentId _: UInt) async throws -> Metadata {
    Metadata(
      originalChecksum: "4e3db09db50373773325e278e4a9919",
      originalSize: 61337,
      originalMimeType: "application/pdf",
      mediaFilename: "username/2024/07/2024-07-18--Invoice.pdf",
      hasArchiveVersion: true,
      originalMetadata: [Metadata.Item](),
      archiveChecksum: "4e3db09db50373773325e278e4a9919",
      archiveMediaFilename: "username/2024/07/2024-07-18--Invoice.pdf",
      originalFilename: "invoice.pdf",
      archiveSize: nil,
      archiveMetadata: [Metadata.Item](),
      lang: "de"
    )
  }

  struct NoteError: Error {}

  public func notes(documentId _: UInt) async -> [Document.Note] {
    notesByDocument.flatMap(\.value)
  }

  public func createNote(documentId: UInt, note: ProtoDocument.Note) async throws -> [Document.Note]
  {
    guard let document = documents[documentId] else {
      throw NoteError()
    }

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

  public func documents(filter _: FilterState) -> PreviewDocumentSource {
    PreviewDocumentSource(
      sequence: documents.map(\.value).sorted(by: { a, b in a.id < b.id }),
      failAfter: failDocumentsAfter)
  }

  /// Every document, in id order: the fixture applies neither the bound nor
  /// the ordering.
  public func documents(modifiedAfter _: Date) -> PreviewDocumentSource {
    documents(filter: .empty)
  }

  // In-memory fixture: paging the full list is the cheap path here.
  public func documentIDs(filter: FilterState) async throws -> [UInt] {
    try await pagedDocumentIDs(filter: filter)
  }

  public func orderedDocumentIDs(filter: FilterState) async throws -> [UInt] {
    try await pagedOrderedDocumentIDs(filter: filter)
  }

  public func documentSyncSnapshots(filter: FilterState) async throws -> [DocumentSyncSnapshot] {
    try await pagedDocumentSyncSnapshots(filter: filter)
  }

  public func trash() async -> [Document] {
    []
  }

  public func restoreTrash(documents _: [UInt]) async {}

  public func emptyTrash(documents _: [UInt]) async {}

  public func thumbnail(document: Document) async throws -> Image? {
    let data = try await thumbnailData(document: document)
    let image = Image(data: data)
    return image
  }

  public func thumbnailData(document: Document) async throws -> Data {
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

  public func suggestions(documentId _: UInt) async -> Suggestions {
    .init(
      correspondents: [1], tags: [2, 3], documentTypes: [4], storagePaths: [2],
      dates: [.now, .now.advanced(by: 86400)])
  }

  struct NotImplemented: Error {}

  public func savedViews() async -> [SavedView] { [] }
  public func create(savedView _: ProtoSavedView) async throws -> SavedView {
    throw NotImplemented()
  }
  public func update(savedView: SavedView) async throws -> SavedView { savedView }
  public func delete(savedView _: SavedView) async throws { throw NotImplemented() }

  public func storagePaths() async -> [StoragePath] { storagePaths.map(\.value) }
  public func create(storagePath _: ProtoStoragePath) async throws -> StoragePath {
    throw NotImplemented()
  }
  public func update(storagePath: StoragePath) async throws -> StoragePath { storagePath }
  public func delete(storagePath _: StoragePath) async throws { throw NotImplemented() }

  public func currentUser() async throws -> User {
    .init(id: 1, isSuperUser: true, username: "user")
  }

  public func users() async -> [User] { users }
  public func groups() async throws -> [UserGroup] { groups }

  public func tasks(limit: UInt) async -> [PaperlessTask] {
    Array(storedTasks.prefix(Int(limit)))
  }

  public func tasks() throws -> InMemoryTaskSource { InMemoryTaskSource(storedTasks) }
  public func task(id _: UInt) async throws -> PaperlessTask? { nil }
  public func task(uuid: UUID) async throws -> PaperlessTask? {
    storedTasks.first { $0.taskId == uuid }
  }

  public func task(id: UInt) throws -> PaperlessTask? { storedTasks.first { $0.id == id } }

  public func acknowledge(tasks _: [UInt]) async throws {}

  public func customFields() async -> [CustomField] { [] }
  public func create(customField _: ProtoCustomField) async throws -> CustomField {
    throw NotImplemented()
  }
  public func update(customField: CustomField) async throws -> CustomField { customField }
  public func delete(customField _: CustomField) async throws { throw NotImplemented() }

  public func serverConfiguration() async throws -> ServerConfiguration {
    ServerConfiguration(id: 1, barcodeAsnPrefix: "ASN")
  }

  public func remoteVersion() async throws -> RemoteVersion {
    RemoteVersion(version: Version(1, 2, 3), updateAvailable: true)
  }

  public nonisolated
    var imageSessionDelegate: (any URLSessionDelegate)?
  { nil }

  public func uiSettings() async -> UISettings {
    UISettings(
      user: User(id: 1, isSuperUser: true, username: "user"),
      settings: UISettingsSettings(),
      permissions: UserPermissions.full
    )
  }

  public func update(settings: UISettingsSettings) async {}

  // MARK: - Share links

  public func shareLinks(documentId: UInt) async throws -> [DataModel.ShareLink] {
    []
  }

  public func create(shareLink: ProtoShareLink) async throws -> DataModel.ShareLink {
    throw NotImplemented()
  }

  public func delete(shareLink: DataModel.ShareLink) async throws {
    throw NotImplemented()
  }
}
