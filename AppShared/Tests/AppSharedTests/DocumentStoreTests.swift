import Common
import CommonTestSupport
import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite
struct DocumentStoreTests {
  // MARK: - Thumbnails

  @Test("fillIfEnabled runs the files step when the phases include it")
  func fillIfEnabledReachesTheFiles() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    var document = Document(
      id: 1, title: "d1", created: Date(timeIntervalSince1970: 1000), tags: [],
      modified: Date(timeIntervalSince1970: 500), owner: .user(1))
    document.modified = Date(timeIntervalSince1970: 500)
    let harness = try await StoreHarness.make(
      documents: [document], fileDownloader: StoreHarness.stubbedDownloader)
    try harness.database.upsertConnection(
      ConnectionRecord(
        id: harness.serverID, url: URL(string: "https://paperless.example.com/api/")!,
        user: .init(id: 1, isSuperUser: true, username: "preview"),
        offlineBrowsingMode: "entireLibrary"))

    await harness.store.fillIfEnabled(phases: [.libraryFiles])

    let rows = try await harness.database.syncRuns()
    #expect(rows.map(\.step) == ["fileFill"])
    #expect(harness.store.libraryFilesInFlight == 0)  // No registry in a fixture store.
    await harness.fileDownloader?.invalidate()
  }

  @Test("Keeping a document records it and queues its files; the projection follows")
  func keepOfflineQueuesTheArchive() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    var document = document(1)
    document.modified = Date(timeIntervalSince1970: 500)
    let harness = try await StoreHarness.make(
      documents: [document], fileDownloader: StoreHarness.stubbedDownloader)

    try await harness.store.setKeptOffline(1, true)

    #expect(try await harness.database.keptOfflineIDs(serverID: harness.serverID) == [1])
    try await waitUntil({ harness.store.isKeptOffline(1) }, "the projection never saw the pin")
    try await waitUntil(
      { StubDownloadURLProtocol.requests.count == 2 }, "the files were never requested")
    #expect(
      Set(StubDownloadURLProtocol.requests.compactMap(\.url?.path))
        == ["/documents/1/download", "/documents/1/thumb"])
    #expect(
      StubDownloadURLProtocol.requests.allSatisfy {
        $0.allowsExpensiveNetworkAccess && $0.allowsConstrainedNetworkAccess
      })
    let status = try #require(harness.store.makeOfflineStatus())
    try await waitUntil(
      { status.keptOfflineFileProgress.totalDocuments == 1 }, "the status never saw the pin")

    try await harness.store.setKeptOffline(1, false)
    try await waitUntil({ !harness.store.isKeptOffline(1) }, "the projection kept the pin")
    await harness.fileDownloader?.invalidate()
  }

  @Test("Keeping a saved view syncs its list, fetches its members and queues their files")
  func keepSavedViewQueuesTheMembers() async throws {
    let lease = await StubDownloadURLProtocol.lease()
    defer { lease.release() }
    StubDownloadURLProtocol.responder = { _ in nil }
    let harness = try await StoreHarness.make(fileDownloader: StoreHarness.stubbedDownloader)
    for (id, title) in [(1, "invoice a"), (2, "other")] as [(UInt, String)] {
      var document = document(id)
      document.title = title
      document.modified = Date(timeIntervalSince1970: 500)
      _ = try await harness.transient.update(document: document)
    }
    let view = try await harness.transient.create(
      savedView: ProtoSavedView(
        name: "invoices",
        filterRules: [
          try #require(FilterRule(ruleType: .title, value: .string(value: "invoice")))
        ]))
    try await harness.database.upsertElement(
      view, of: SavedViewRecord.self, serverID: harness.serverID)

    #expect(await harness.store.cachedDocumentCount(savedView: view) == nil)

    try await harness.store.setKeptOffline(savedView: view, true)

    #expect(await harness.store.cachedDocumentCount(savedView: view) == 1)
    let viewKey = QueryKey(serverID: harness.serverID, filter: FilterState(savedView: view))
    #expect(
      try await harness.database.queryStatus(queryKey: viewKey, serverID: harness.serverID)
        .isComplete)

    try await waitUntil(
      { harness.store.isKeptOffline(savedView: view.id) }, "the projection never saw the view")
    #expect(try await harness.database.document(serverID: harness.serverID, id: 1) != nil)
    try await waitUntil({ harness.store.isOnDevice(1) }, "the projection never saw the member")
    #expect(!harness.store.isKeptOffline(1))
    #expect(harness.store.isKeptOfflineBySavedView(1))
    #expect(harness.store.keptOfflineViews(for: 1).map(\.id) == [view.id])
    #expect(harness.store.keptOfflineBySavedViewsDescription(for: 1)?.contains(view.name) == true)
    #expect(!harness.store.isOnDevice(2))
    #expect(harness.store.keptOfflineBySavedViewsDescription(for: 2) == nil)
    try await waitUntil(
      { StubDownloadURLProtocol.requests.count == 2 }, "the member's files were never requested")
    #expect(
      Set(StubDownloadURLProtocol.requests.compactMap(\.url?.path))
        == ["/documents/1/download", "/documents/1/thumb"])
    #expect(
      StubDownloadURLProtocol.requests.allSatisfy {
        $0.allowsExpensiveNetworkAccess && $0.allowsConstrainedNetworkAccess
      })
    let status = try #require(harness.store.makeOfflineStatus())
    try await waitUntil(
      { status.keptOfflineViewProgress[view.id]?.totalDocuments == 1 },
      "the status never saw the view")
    try await waitUntil(
      { status.keptOfflineFileProgress.totalDocuments == 1 }, "the status never saw the member")

    try await harness.store.setKeptOffline(savedView: view, false)
    try await waitUntil(
      { !harness.store.isKeptOffline(savedView: view.id) }, "the projection kept the view")
    try await waitUntil({ !harness.store.isOnDevice(1) }, "the member stayed on the device")
    #expect(harness.store.keptOfflineViews(for: 1).isEmpty)
    #expect(harness.store.keptOfflineBySavedViewsDescription(for: 1) == nil)
    await harness.fileDownloader?.invalidate()
  }

  @Test(
    "A kept view is not marked complete when fetching its rows fails",
    .bug("https://github.com/paulgessinger/swift-paperless/issues/1000", id: 1000))
  func keepSavedViewRowFetchFailureLeavesOrderIncomplete() async throws {
    let harness = try await StoreHarness.make()
    var doc = document(1)
    doc.title = "invoice a"
    doc.modified = Date(timeIntervalSince1970: 500)
    _ = try await harness.transient.update(document: doc)
    let view = try await harness.transient.create(
      savedView: ProtoSavedView(
        name: "invoices",
        filterRules: [
          try #require(FilterRule(ruleType: .title, value: .string(value: "invoice")))
        ]))
    try await harness.database.upsertElement(
      view, of: SavedViewRecord.self, serverID: harness.serverID)
    harness.transient.documentsByIDError = URLError(.networkConnectionLost)

    await #expect(throws: URLError.self) {
      try await harness.store.setKeptOffline(savedView: view, true)
    }

    let key = QueryKey(serverID: harness.serverID, filter: FilterState(savedView: view))
    let status = try await harness.database.queryStatus(queryKey: key, serverID: harness.serverID)
    #expect(!status.isComplete)
    #expect(try await harness.database.document(serverID: harness.serverID, id: 1) == nil)
  }

  @Test(
    "A kept view released mid-sync is not written or stamped complete",
    .bug("https://github.com/paulgessinger/swift-paperless/issues/1000", id: 1000))
  func keepSavedViewReleasedMidSyncWritesNothing() async throws {
    let harness = try await StoreHarness.make()
    var doc = document(1)
    doc.title = "invoice a"
    doc.modified = Date(timeIntervalSince1970: 500)
    _ = try await harness.transient.update(document: doc)
    let view = try await harness.transient.create(
      savedView: ProtoSavedView(
        name: "invoices",
        filterRules: [
          try #require(FilterRule(ruleType: .title, value: .string(value: "invoice")))
        ]))
    try await harness.database.upsertElement(
      view, of: SavedViewRecord.self, serverID: harness.serverID)
    let database = harness.database
    let serverID = harness.serverID
    harness.transient.onRequest = { request in
      guard request == "fetch" else { return }
      try? await database.releaseOfflineView(serverID: serverID, savedViewID: view.id)
    }

    try await harness.store.setKeptOffline(savedView: view, true)

    let key = QueryKey(serverID: harness.serverID, filter: FilterState(savedView: view))
    let status = try await harness.database.queryStatus(queryKey: key, serverID: harness.serverID)
    #expect(!status.isComplete)
    #expect(status.totalCount == nil)
    #expect(try await harness.database.document(serverID: harness.serverID, id: 1) == nil)
  }

  @Test("Multiple kept saved views, uncached view names, and individual pins combine cleanly")
  func keptOfflineDescriptionsAndSorting() async throws {
    let harness = try await StoreHarness.make(documents: [document(1)])
    let viewB = SavedView(id: 2, name: "Taxes", filterRules: [])
    let viewA = SavedView(id: 1, name: "Anna", filterRules: [])
    try await harness.database.upsertElement(
      viewB, of: SavedViewRecord.self, serverID: harness.serverID)
    try await harness.database.upsertElement(
      viewA, of: SavedViewRecord.self, serverID: harness.serverID)

    // Keep viewA, viewB, and an uncached view 99, plus an individual pin on doc 1.
    for id: UInt in [2, 1, 99] {
      try await harness.database.keepOfflineView(serverID: harness.serverID, savedViewID: id)
      try await harness.database.replaceKeptOfflineViewMembers(
        serverID: harness.serverID, savedViewID: id, documentIDs: [1])
    }
    try await harness.store.setKeptOffline(1, true)

    try await waitUntil(
      {
        harness.store.keptOfflineViewIDs == [1, 2, 99]
          && harness.store.isKeptOffline(1)
          && harness.store.keptOfflineViews(for: 1).map(\.id) == [1, 2]
      }, "projection did not reflect all kept views and individual pin")

    // Uncached view sorts first by empty name, then localized name order with id tie-break.
    #expect(harness.store.keptOfflineSavedViews.map(\.id) == [99, 1, 2])
    let multiDescription = try #require(harness.store.keptOfflineBySavedViewsDescription(for: 1))
    #expect(multiDescription.contains("Anna"))
    #expect(multiDescription.contains("Taxes"))
    #expect(
      multiDescription.contains(
        String(localized: .settings(.offlineSyncKeptOfflineUnknownView))))

    // Progress observer populates initial read and surfaces query sync errors.
    let progress = try #require(harness.store.makeKeptOfflineViewProgress())
    try await waitUntil(
      { progress.progressByView?[1]?.totalDocuments == 1 },
      "kept view progress never reported initial read")
    let keyA = QueryKey(serverID: harness.serverID, filter: FilterState(savedView: viewA))
    try await harness.database.recordQuerySyncError(
      serverID: harness.serverID, queryKey: keyA.rawValue, savedViewName: viewA.name,
      message: "Server error")
    try await waitUntil(
      { progress.syncError(for: viewA)?.message == "Server error" },
      "kept view progress never saw sync error")

    // Release two views: only view 99 (uncached) remains → unknown-view description.
    try await harness.store.stopKeepingOffline(savedViewID: 1)
    try await harness.store.stopKeepingOffline(savedViewID: 2)
    // The view ids and each document's views are separate observations.
    try await waitUntil(
      {
        harness.store.keptOfflineViewIDs == [99]
          && harness.store.projection?.keptOfflineViewsByDocument[1] == [99]
      }, "released views stayed in projection")
    #expect(harness.store.isKeptOffline(1))
    #expect(harness.store.isKeptOfflineBySavedView(1))
    #expect(
      harness.store.keptOfflineBySavedViewsDescription(for: 1)
        == String(localized: .app(.keptOfflineByUnknownSavedView)))
  }

  @Test("A thumbnail request is keyed by the session's server and the document's version")
  func thumbnailRequestCarriesTheImageID() async throws {
    let harness = try await StoreHarness.make()

    let request = try harness.store.thumbnailImageRequest(for: document(10))

    #expect(
      request.userInfo[.imageIdKey] as? String
        == ThumbnailImageID.make(serverID: harness.serverID, document: document(10)))
    #expect(request.urlRequest != nil)
  }

  // MARK: - updateDocument

  @Test(
    "updateDocument drops inbox tags only when the server setting asks for it",
    arguments: [true, false])
  func updateDocumentInboxTags(removeInboxTags: Bool) async throws {
    let harness = try await StoreHarness.make(
      settings: UISettingsSettings(
        documentEditing: UISettingsDocumentEditing(removeInboxTags: removeInboxTags)))
    let inbox = try await harness.transient.create(
      tag: ProtoTag(isInboxTag: true, name: "Inbox", color: tagColor)
    ).id

    // Someone else added tag 30 after the draft was made.
    try await harness.transient.update(document: document(10, tags: [inbox, 20, 30]))
    var draft = DocumentDraft(document(10, tags: [inbox, 20]))
    draft.edited.title = "edited"

    let updated = try await harness.store.updateDocument(draft)

    #expect(updated.title == "edited")
    #expect(updated.tags == (removeInboxTags ? [20, 30] : [inbox, 20, 30]))
  }

  @Test("updateDocument leaves what the draft didn't change as the server has it")
  func updateDocumentWritesOnlyChanges() async throws {
    let harness = try await StoreHarness.make()
    var remote = document(10, tags: [3])
    remote.correspondent = 5
    try await harness.transient.update(document: remote)
    var draft = DocumentDraft(document(10, tags: [1]))
    draft.edited.title = "edited"

    let updated = try await harness.store.updateDocument(draft)

    #expect(updated.title == "edited")
    #expect(updated.tags == [3])
    #expect(updated.correspondent == 5)
  }

  @Test("updateDocument emits .changed before the write and .changeReceived after it")
  func updateDocumentEventOrder() async throws {
    let harness = try await StoreHarness.make()
    let events = harness.store.events.subscribe()

    try await harness.transient.update(document: document(10))
    var draft = DocumentDraft(document(10))
    draft.edited.title = "edited"

    let updated = try await harness.store.updateDocument(draft)

    var iterator = events.makeAsyncIterator()
    guard case .changed(let sent) = await iterator.next() else {
      Issue.record("first event was not .changed")
      return
    }
    guard case .changeReceived(let received) = await iterator.next() else {
      Issue.record("second event was not .changeReceived")
      return
    }
    #expect(sent.id == 10)
    #expect(received == updated)
  }

  @Test("updateDocument refuses before the request when the user may not change documents")
  func updateDocumentPermissionDenied() async throws {
    let harness = try await StoreHarness.make(
      permissions: .full { $0.set(.change, to: false, for: .document) })
    let events = harness.store.events.subscribe()

    await #expect(throws: PermissionsError.self) {
      try await harness.store.updateDocument(DocumentDraft(document(10)))
    }

    // Nothing was emitted: the refusal comes before `.changed`.
    harness.store.events.finishAll()
    var emitted = 0
    for await _ in events { emitted += 1 }
    #expect(emitted == 0)
  }

  // MARK: - removeInboxTags

  @Test("removeInboxTags applies to the server's document, and caches and announces the result")
  func removeInboxTagsFromStaleDocument() async throws {
    let cached = document(10, tags: [1, 2])
    let harness = try await StoreHarness.make(
      tags: [tag(1, inbox: true), tag(2)], documents: [cached])
    let inbox = try await harness.transient.create(
      tag: ProtoTag(isInboxTag: true, name: "Inbox", color: tagColor))
    // The server's copy has a new title and a tag the cached row lacks.
    var remote = document(10, tags: [inbox.id, 2, 3])
    remote.title = "renamed elsewhere"
    _ = try await harness.transient.update(document: remote)
    let events = harness.store.events.subscribe()

    let updated = try await harness.store.removeInboxTags(from: cached)

    #expect(updated.tags == [2, 3])
    #expect(updated.title == "renamed elsewhere")
    let row = try await harness.database.document(serverID: harness.serverID, id: 10)
    #expect(row?.tags == [2, 3])
    #expect(row?.title == "renamed elsewhere")

    var iterator = events.makeAsyncIterator()
    guard case .changed = await iterator.next(),
      case .changeReceived(let received) = await iterator.next()
    else {
      Issue.record("expected .changed, then .changeReceived")
      return
    }
    #expect(received == updated)
  }

  @Test("removeInboxTags fails without touching the cache when the document is gone")
  func removeInboxTagsMissingDocument() async throws {
    let cached = document(10, tags: [1, 2])
    let harness = try await StoreHarness.make(
      tags: [tag(1, inbox: true), tag(2)], documents: [cached])

    await #expect(throws: RequestError.self) {
      try await harness.store.removeInboxTags(from: cached)
    }

    let row = try await harness.database.document(serverID: harness.serverID, id: 10)
    #expect(row?.tags == [1, 2])
  }

  @Test("removeInboxTags refuses when the user may not change documents")
  func removeInboxTagsPermissionDenied() async throws {
    let harness = try await StoreHarness.make(
      permissions: .full { $0.set(.change, to: false, for: .document) })

    await #expect(throws: PermissionsError.self) {
      try await harness.store.removeInboxTags(from: document(10))
    }
  }

  @Test("deleteDocument refuses when the user may not delete documents")
  func deleteDocumentPermissionDenied() async throws {
    let harness = try await StoreHarness.make(
      permissions: .full { $0.set(.delete, to: false, for: .document) })

    await #expect(throws: PermissionsError.self) {
      try await harness.store.deleteDocument(document(10))
    }
  }

  // MARK: - Custom fields

  @Test("Custom field writes reach the repository and the projection")
  func customFieldCRUD() async throws {
    let harness = try await StoreHarness.make()
    let store = harness.store

    let created = try await store.create(
      customField: ProtoCustomField(
        name: "Status", dataType: .select,
        extraData: .init(selectOptions: [.init(id: "", label: "Open")])))
    #expect(created.extraData.selectOptions.allSatisfy { !$0.id.isEmpty })
    try await waitUntil(
      { store.customFields[created.id] == created }, "the projection never saw the field")

    var edited = created
    edited.name = "State"
    try await store.update(customField: edited)
    #expect(try await harness.transient.customFields() == [edited])
    try await waitUntil(
      { store.customFields[created.id] == edited }, "the projection never saw the rename")

    try await store.delete(customField: edited)
    #expect(try await harness.transient.customFields().isEmpty)
    try await waitUntil(
      { store.customFields.isEmpty }, "the projection never saw the delete")
  }

  @Test("Custom field writes are refused without the permission")
  func customFieldPermissionDenied() async throws {
    let field = CustomField(id: 1, name: "Note", dataType: .string)
    let harness = try await StoreHarness.make(
      permissions: .full {
        $0.set(.add, to: false, for: .customField)
        $0.set(.change, to: false, for: .customField)
        $0.set(.delete, to: false, for: .customField)
      })
    _ = try await harness.transient.add(customField: field)

    var edited = field
    edited.name = "Changed"
    await #expect(throws: PermissionsError.self) {
      try await harness.store.create(customField: ProtoCustomField(name: "New"))
    }
    await #expect(throws: PermissionsError.self) {
      try await harness.store.update(customField: edited)
    }
    await #expect(throws: PermissionsError.self) {
      try await harness.store.delete(customField: field)
    }
    #expect(try await harness.transient.customFields() == [field])
  }

  private func customFieldDocument(_ id: UInt, _ json: String) throws -> Document {
    var doc = document(id)
    doc.customFields = try JSONDecoder().decode(
      CustomFieldRawEntryList.self, from: Data(json.utf8))
    return doc
  }

  @Test("Removed options and fields are taken out of cached documents")
  func customFieldCachedDocuments() async throws {
    let harness = try await StoreHarness.make()
    let (store, database, server) = (harness.store, harness.database, harness.serverID)
    let field = try await store.create(
      customField: ProtoCustomField(
        name: "Status", dataType: .select,
        extraData: .init(selectOptions: [.init(id: "", label: "A"), .init(id: "", label: "B")])))
    let (a, b) = (field.extraData.selectOptions[0].id, field.extraData.selectOptions[1].id)
    func entry(_ value: String) -> String { #"{"field":\#(field.id),"value":\#(value)}"# }
    let other = #"{"field":999,"value":"x"}"#
    try await database.upsertDocuments(
      [
        customFieldDocument(1, "[\(entry("\"\(a)\"")),\(other)]"),
        customFieldDocument(2, "[\(entry("\"\(b)\""))]"),
      ], serverID: server)

    var edited = field
    edited.extraData.selectOptions.removeFirst()
    try await store.update(customField: edited)
    #expect(
      try await database.document(serverID: server, id: 1)
        == customFieldDocument(1, "[\(entry("null")),\(other)]"))
    #expect(
      try await database.document(serverID: server, id: 2)
        == customFieldDocument(2, "[\(entry("\"\(b)\""))]"))

    try await store.delete(customField: edited)
    #expect(
      try await database.document(serverID: server, id: 1)
        == customFieldDocument(1, "[\(other)]"))
    #expect(
      try await database.document(serverID: server, id: 2) == customFieldDocument(2, "[]"))
  }

  @Test("An option that a sync brings in during the save keeps its values")
  func customFieldOptionAddedDuringSave() async throws {
    let harness = try await StoreHarness.make()
    let (database, server) = (harness.database, harness.serverID)
    let field = try await harness.store.create(
      customField: ProtoCustomField(
        name: "Status", dataType: .select,
        extraData: .init(selectOptions: [.init(id: "", label: "A")])))
    var synced = field
    synced.extraData.selectOptions.append(.init(id: "elsewhere", label: "B"))
    let doc = try customFieldDocument(1, #"[{"field":\#(field.id),"value":"elsewhere"}]"#)

    harness.transient.onRequest = { [synced] request in
      guard request == "customField" else { return }
      try? await database.upsertElement(synced, of: CustomFieldRecord.self, serverID: server)
      try? await database.upsertDocument(doc, serverID: server)
    }
    var edited = field
    edited.name = "State"
    try await harness.store.update(customField: edited)

    #expect(try await database.document(serverID: server, id: 1) == doc)
  }

  @Test("A rejected save or delete leaves cached documents alone")
  func customFieldRejected() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server)
    // Refuses both requests: the backend is too old.
    let repository = await CachingRepository(
      wrapping: ApiRepository(
        connection: Connection(
          url: URL(string: "http://localhost:1")!, token: "t", identityName: nil,
          serverID: server),
        mode: .release, contentStore: nil, fileIndex: nil,
        knownVersions: BackendVersions(apiVersion: 7, backendVersion: Version(2, 14, 7))),
      database: database, serverID: server)
    let field = CustomField(
      id: 1, name: "Status", dataType: .select,
      extraData: .init(selectOptions: [.init(id: "a", label: "A")]))
    let doc = try customFieldDocument(1, #"[{"field":1,"value":"a"}]"#)
    try await database.upsertElement(field, of: CustomFieldRecord.self, serverID: server)
    try await database.upsertDocument(doc, serverID: server)

    var edited = field
    edited.extraData.selectOptions = []
    await #expect(throws: RequestError.self) {
      _ = try await repository.update(customField: edited)
    }
    await #expect(throws: RequestError.self) {
      try await repository.delete(customField: field)
    }
    #expect(try await database.document(serverID: server, id: 1) == doc)
  }

  // MARK: - Tag hierarchy

  @Test("tagAncestors walks the parent chain, nearest first, and stops at a cycle")
  func tagAncestors() async throws {
    // 1 ← 2 ← 3, and 5 ↔ 6 form a cycle.
    let harness = try await StoreHarness.make(tags: [
      tag(1), tag(2, parent: 1), tag(3, parent: 2), tag(5, parent: 6), tag(6, parent: 5),
    ])

    #expect(harness.store.tagAncestors(of: 3) == [2, 1])
    #expect(harness.store.tagAncestors(of: 1) == [])
    #expect(harness.store.tagAncestors(of: 5) == [6])
    #expect(harness.store.tagAncestors(of: 99) == [])
  }

  @Test("tagDescendants collects every level below a tag")
  func tagDescendants() async throws {
    // 1 ← 2 ← 3 and 1 ← 4.
    let harness = try await StoreHarness.make(tags: [
      tag(1), tag(2, parent: 1), tag(3, parent: 2), tag(4, parent: 1),
    ])

    #expect(harness.store.tagDescendants(of: 1) == [2, 3, 4])
    #expect(harness.store.tagDescendants(of: 2) == [3])
    #expect(harness.store.tagDescendants(of: 3) == [])
  }

  // MARK: - Sync

  @Test("sync copies the repository's elements into the projection")
  func syncFillsProjection() async throws {
    let harness = try await StoreHarness.make()
    harness.transient.addUser(StoreHarness.user)
    try harness.transient.login(userId: StoreHarness.user.id)
    let created = try await harness.transient.create(
      tag: ProtoTag(name: "Invoices", color: tagColor))

    try await harness.store.sync()

    try await waitUntil({ harness.store.tags[created.id] != nil }, "synced tag never appeared")
    #expect(harness.store.tags[created.id]?.name == "Invoices")
  }
}
