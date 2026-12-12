import Common
import DataModel
import Foundation
import Testing

@testable import Networking

@Suite struct EndpointTest {

  // MARK: - Basic Initialization Tests

  @Test func testInitialization() {
    let endpoint = Endpoint(path: "/api/test", queryItems: [])
    #expect(endpoint.path == "/api/test")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testInitializationWithQueryItems() {
    let queryItems = [
      URLQueryItem(name: "key1", value: "value1"),
      URLQueryItem(name: "key2", value: "value2"),
    ]
    let endpoint = Endpoint(path: "/api/test", queryItems: queryItems)
    #expect(endpoint.path == "/api/test")
    #expect(endpoint.queryItems.count == 2)
    #expect(endpoint.queryItems[0].name == "key1")
    #expect(endpoint.queryItems[0].value == "value1")
  }

  // MARK: - Static Factory Method Tests

  @Test func testRoot() {
    let endpoint = Endpoint.root()
    #expect(endpoint.path == "/api")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testRemoteVersion() {
    let endpoint = Endpoint.remoteVersion()
    #expect(endpoint.path == "/api/remote_version")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testDocumentsWithPageAndRules() {
    let endpoint = Endpoint.documents(page: 2, rules: [], pageSize: 50)
    #expect(endpoint.path == "/api/documents")
    // page, truncate_content, page_size, full_perms (the full list always pulls detail).
    #expect(endpoint.queryItems.count == 4)
    #expect(endpoint.queryItems.contains { $0.name == "page" && $0.value == "2" })
    #expect(endpoint.queryItems.contains { $0.name == "truncate_content" && $0.value == "true" })
    #expect(endpoint.queryItems.contains { $0.name == "page_size" && $0.value == "50" })
    #expect(endpoint.queryItems.contains { $0.name == "full_perms" && $0.value == "true" })
  }

  @Test func testDocumentsDefaultPageSize() {
    let endpoint = Endpoint.documents(page: 1, rules: [])
    #expect(endpoint.queryItems.contains { $0.name == "page_size" })
  }

  @Test func testDocumentsFullListCarriesFullPerms() {
    // The full list shape always pulls object detail in bulk.
    let endpoint = Endpoint.documents(page: 1, rules: [])
    #expect(endpoint.queryItems.contains { $0.name == "full_perms" && $0.value == "true" })
  }

  @Test func testDocumentsFilterCarriesFullPerms() {
    let endpoint = Endpoint.documents(page: 1, filter: .empty)
    #expect(endpoint.queryItems.contains { $0.name == "full_perms" && $0.value == "true" })
    // Still carries ordering (the QueryKey-relevant param).
    #expect(endpoint.queryItems.contains { $0.name == "ordering" })
  }

  @Test func testDocumentsByIDs() {
    let endpoint = Endpoint.documents(ids: [3, 1, 2])
    #expect(endpoint.path == "/api/documents")
    #expect(endpoint.queryItems.contains { $0.name == "id__in" && $0.value == "3,1,2" })
    // One page holds all of them, in the full cached shape.
    #expect(endpoint.queryItems.contains { $0.name == "page_size" && $0.value == "3" })
    #expect(endpoint.queryItems.contains { $0.name == "full_perms" && $0.value == "true" })
  }

  @Test func testDocumentsModifiedAfter() throws {
    // 03:00 GMT on 12 December is 19:00 on 11 December in Los Angeles.
    let watermark = try Date("2026-12-12T03:00:00Z", strategy: .iso8601)
    let endpoint = Endpoint.documents(page: 1, modifiedAfter: watermark)
    let items = Dictionary(
      uniqueKeysWithValues: endpoint.queryItems.map { ($0.name, $0.value) })

    #expect(endpoint.path == "/api/documents")
    // An instant, one second before the watermark.
    #expect(items["modified__gt"] == "2026-12-12T02:59:59Z")
    // The guard is two days before the watermark's GMT date, so it is before
    // 11 December, the watermark's date in Los Angeles.
    #expect(items["modified__date__gt"] == "2026-12-10")
    #expect(items["ordering"] == "modified,id")
    #expect(items["full_perms"] == "true")
    #expect(items["page"] == "1")

    let url = try #require(endpoint.url(url: URL(string: "https://example.com")!))
    let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.query)
    #expect(query.contains("modified__gt=2026-12-12T02:59:59Z"))
    #expect(query.contains("modified__date__gt=2026-12-10"))
  }

  @Test func testDocumentsModifiedAfterKeepsOverlapWithFractionalSeconds() throws {
    let watermark = try Date("2026-12-12T03:00:00Z", strategy: .iso8601)
      .addingTimeInterval(0.9)
    let endpoint = Endpoint.documents(page: 1, modifiedAfter: watermark)
    let value = try #require(endpoint.queryItems.first { $0.name == "modified__gt" }?.value)
    let bound = try Date(value, strategy: .iso8601)
    // Whatever the formatter does with the fraction, the bound stays below the
    // watermark, so a document modified exactly at it is returned.
    #expect(bound < watermark)
    #expect(watermark.timeIntervalSince(bound) <= 2)
  }

  @Test func testDocumentContentsByIDs() {
    let endpoint = Endpoint.documentContents(ids: [3, 1])
    #expect(endpoint.path == "/api/documents")
    #expect(endpoint.queryItems.contains { $0.name == "id__in" && $0.value == "3,1" })
    #expect(endpoint.queryItems.contains { $0.name == "page_size" && $0.value == "2" })
    #expect(
      endpoint.queryItems.contains {
        $0.name == "fields" && $0.value == "id,modified,versions,content"
      })
    // The text is wanted whole.
    #expect(!endpoint.queryItems.contains { $0.name == "truncate_content" })
  }

  @Test func testDocumentIDFilterNeedsVersion2() {
    #expect(!BackendFeature.hasDuplicatesFilter.isSupported(on: Version(3, 1, 0), api: 10))
    #expect(BackendFeature.hasDuplicatesFilter.isSupported(on: Version(3, 2, 0), api: 10))
    #expect(!BackendFeature.documentIDFilter.isSupported(on: Version(1, 17, 4), api: 3))
    #expect(BackendFeature.documentIDFilter.isSupported(on: Version(2, 0, 0), api: 3))
  }

  @Test func testRemoveInboxTagsNeedsVersion2_5() {
    #expect(!BackendFeature.removeInboxTags.isSupported(on: Version(2, 4, 3), api: 4))
    #expect(BackendFeature.removeInboxTags.isSupported(on: Version(2, 5, 0), api: 4))
  }

  @Test func testDocumentsIdOnlyOmitsFullPerms() {
    // The id-only (Tier-0) projection stays lean — `fields=id` + expanded
    // permissions would be contradictory anyway.
    let endpoint = Endpoint.documents(page: 1, rules: [], fields: ["id"])
    #expect(endpoint.queryItems.contains { $0.name == "fields" && $0.value == "id" })
    #expect(!endpoint.queryItems.contains { $0.name == "full_perms" })
  }

  @Test func testDocumentsOptOutOfFullPerms() {
    // Probes that read only the envelope don't want the per-object permission
    // expansion.
    let endpoint = Endpoint.documents(page: 1, rules: [], fullPerms: false)
    #expect(!endpoint.queryItems.contains { $0.name == "full_perms" })
  }

  @Test func testDocumentsStableOrderingAppendsIdTiebreak() {
    // Every sort field the UI offers is non-unique, so paging the whole answer
    // needs a unique secondary key or rows slip between page boundaries.
    var filter = FilterState.empty
    filter.sortField = .created
    filter.sortOrder = .descending
    let endpoint = Endpoint.documents(page: 1, filter: filter, stableOrdering: true)
    let ordering = endpoint.queryItems.first { $0.name == "ordering" }?.value
    #expect(ordering == "-created,id")
  }

  @Test func testDocumentsWithoutStableOrderingKeepsBareSort() {
    var filter = FilterState.empty
    filter.sortField = .created
    filter.sortOrder = .descending
    let endpoint = Endpoint.documents(page: 1, filter: filter)
    #expect(endpoint.queryItems.first { $0.name == "ordering" }?.value == "-created")
  }

  @Test func testDocumentsStableOrderingDoesNotRepeatId() {
    // Already sorting on the unique key — appending it again would be noise.
    var filter = FilterState.empty
    filter.sortField = .other("id")
    filter.sortOrder = .ascending
    let endpoint = Endpoint.documents(page: 1, filter: filter, stableOrdering: true)
    #expect(endpoint.queryItems.first { $0.name == "ordering" }?.value == "id")
  }

  @Test func testDocumentsStableOrderingDedupesDescendingId() {
    // Already sorted on the unique key, just descending — the tiebreak must not
    // re-append it in the other direction.
    var filter = FilterState.empty
    filter.sortField = .other("id")
    filter.sortOrder = .descending
    let endpoint = Endpoint.documents(page: 1, filter: filter, stableOrdering: true)
    #expect(endpoint.queryItems.first { $0.name == "ordering" }?.value == "-id")
  }

  @Test func testDocumentsStableOrderingSkipsCustomField() {
    var filter = FilterState.empty
    filter.sortField = .customField(5)
    filter.sortOrder = .descending
    let endpoint = Endpoint.documents(page: 1, filter: filter, stableOrdering: true)
    #expect(endpoint.queryItems.first { $0.name == "ordering" }?.value == "-custom_field_5")
  }

  @Test(
    "Saved view sorted by a custom field orders without id tiebreak",
    arguments: [(false, "custom_field_5"), (true, "-custom_field_5")])
  func testSavedViewCustomFieldOrdering(sortReverse: Bool, expected: String) throws {
    let json = """
      {"id": 1, "name": "By date field", "sort_field": "custom_field_5",
       "sort_reverse": \(sortReverse), "filter_rules": []}
      """
    let view = try JSONDecoder().decode(ApiSavedView.self, from: Data(json.utf8)).domain
    var filter = FilterState.empty
    filter.sortField = try #require(view.sortField)
    filter.sortOrder = view.sortOrder
    let endpoint = Endpoint.documents(page: 1, filter: filter, stableOrdering: true)
    #expect(endpoint.queryItems.first { $0.name == "ordering" }?.value == expected)
  }

  @Test func testDocument() {
    let endpoint = Endpoint.document(id: 123)
    #expect(endpoint.path == "/api/documents/123")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "full_perms")
    #expect(endpoint.queryItems[0].value == "true")
  }

  @Test func testDocumentWithoutFullPerms() {
    let endpoint = Endpoint.document(id: 456, fullPerms: false)
    #expect(endpoint.path == "/api/documents/456")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testMetadata() {
    let endpoint = Endpoint.metadata(documentId: 789)
    #expect(endpoint.path == "/api/documents/789/metadata")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testNotes() {
    let endpoint = Endpoint.notes(documentId: 100)
    #expect(endpoint.path == "/api/documents/100/notes")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testNote() {
    let endpoint = Endpoint.note(documentId: 200, noteId: 5)
    #expect(endpoint.path == "/api/documents/200/notes")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "id")
    #expect(endpoint.queryItems[0].value == "5")
  }

  @Test func testThumbnail() {
    let endpoint = Endpoint.thumbnail(documentId: 300)
    #expect(endpoint.path == "/api/documents/300/thumb")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testThumbnailWithVersion() {
    let endpoint = Endpoint.thumbnail(documentId: 16, version: 35)
    #expect(endpoint.path == "/api/documents/16/thumb")
    #expect(endpoint.queryItems == [URLQueryItem(name: "version", value: "35")])
  }

  @Test func testDownload() {
    let endpoint = Endpoint.download(documentId: 400)
    #expect(endpoint.path == "/api/documents/400/download")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testDownloadWithOriginalAndVersion() {
    let endpoint = Endpoint.download(documentId: 16, original: true, version: 35)
    #expect(endpoint.path == "/api/documents/16/download")
    #expect(
      endpoint.queryItems == [
        URLQueryItem(name: "original", value: "true"),
        URLQueryItem(name: "version", value: "35"),
      ])
  }

  @Test func testSuggestions() {
    let endpoint = Endpoint.suggestions(documentId: 500)
    #expect(endpoint.path == "/api/documents/500/suggestions")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testNextAsn() {
    let endpoint = Endpoint.nextAsn()
    #expect(endpoint.path == "/api/documents/next_asn")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testCorrespondents() {
    let endpoint = Endpoint.correspondents()
    #expect(endpoint.path == "/api/correspondents")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "page_size")
  }

  @Test func testCreateCorrespondent() {
    let endpoint = Endpoint.createCorrespondent()
    #expect(endpoint.path == "/api/correspondents")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testCorrespondent() {
    let endpoint = Endpoint.correspondent(id: 42)
    #expect(endpoint.path == "/api/correspondents/42")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testDocumentTypes() {
    let endpoint = Endpoint.documentTypes()
    #expect(endpoint.path == "/api/document_types")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "page_size")
  }

  @Test func testCreateDocumentType() {
    let endpoint = Endpoint.createDocumentType()
    #expect(endpoint.path == "/api/document_types")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testDocumentType() {
    let endpoint = Endpoint.documentType(id: 7)
    #expect(endpoint.path == "/api/document_types/7")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testTags() {
    let endpoint = Endpoint.tags()
    #expect(endpoint.path == "/api/tags")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "page_size")
  }

  @Test func testCreateTag() {
    let endpoint = Endpoint.createTag()
    #expect(endpoint.path == "/api/tags")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testTag() {
    let endpoint = Endpoint.tag(id: 99)
    #expect(endpoint.path == "/api/tags/99")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testCreateDocument() {
    let endpoint = Endpoint.createDocument()
    #expect(endpoint.path == "/api/documents/post_document")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testDocumentShareLinks() {
    let endpoint = Endpoint.shareLinks(documentId: 123)
    #expect(endpoint.path == "/api/documents/123/share_links")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test(.bug("https://github.com/paulgessinger/swift-paperless/issues/647", id: 647))
  func testDocumentPage() {
    let endpoint = Endpoint.documentPage(documentId: 456)
    #expect(endpoint.path == "/documents/456")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testSavedViews() {
    let endpoint = Endpoint.savedViews()
    #expect(endpoint.path == "/api/saved_views")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "page_size")
  }

  @Test func testCreateSavedView() {
    let endpoint = Endpoint.createSavedView()
    #expect(endpoint.path == "/api/saved_views")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testSavedView() {
    let endpoint = Endpoint.savedView(id: 13)
    #expect(endpoint.path == "/api/saved_views/13")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testStoragePaths() {
    let endpoint = Endpoint.storagePaths()
    #expect(endpoint.path == "/api/storage_paths")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "page_size")
  }

  @Test func testCreateStoragePath() {
    let endpoint = Endpoint.createStoragePath()
    #expect(endpoint.path == "/api/storage_paths")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testStoragePath() {
    let endpoint = Endpoint.storagePath(id: 8)
    #expect(endpoint.path == "/api/storage_paths/8")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testUsers() {
    let endpoint = Endpoint.users()
    #expect(endpoint.path == "/api/users")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "page_size")
  }

  @Test func testGroups() {
    let endpoint = Endpoint.groups()
    #expect(endpoint.path == "/api/groups")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "page_size")
  }

  @Test func testUISettings() {
    let endpoint = Endpoint.uiSettings()
    #expect(endpoint.path == "/api/ui_settings")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testTasksDefault() {
    let endpoint = Endpoint.tasks()
    #expect(endpoint.path == "/api/tasks")
    #expect(endpoint.queryItems.count == 2)
    #expect(endpoint.queryItems.contains { $0.name == "acknowledged" && $0.value == "false" })
    #expect(endpoint.queryItems.contains { $0.name == "page_size" && $0.value == "100000" })
  }

  @Test func testTasksAcknowledged() {
    let endpoint = Endpoint.tasks(acknowledged: true)
    #expect(endpoint.queryItems.contains { $0.name == "acknowledged" && $0.value == "true" })
  }

  @Test func testTasksPageSize() {
    let endpoint = Endpoint.tasks(pageSize: 250)
    #expect(endpoint.queryItems.contains { $0.name == "page_size" && $0.value == "250" })
  }

  @Test func testTask() {
    let endpoint = Endpoint.task(id: 55)
    #expect(endpoint.path == "/api/tasks/55")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testAcknowledgeTasksV1() {
    let endpoint = Endpoint.acknowlegdeTasksV1()
    #expect(endpoint.path == "/api/acknowledge_tasks")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testAcknowledgeTasks() {
    let endpoint = Endpoint.acknowlegdeTasks()
    #expect(endpoint.path == "/api/tasks/acknowledge")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testCustomFields() {
    let endpoint = Endpoint.customFields()
    #expect(endpoint.path == "/api/custom_fields")
    #expect(endpoint.queryItems.count == 1)
    #expect(endpoint.queryItems[0].name == "page_size")
  }

  @Test func testAppConfiguration() {
    let endpoint = Endpoint.appConfiguration()
    #expect(endpoint.path == "/api/config")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testCreateShareLink() {
    let endpoint = Endpoint.createShareLink()
    #expect(endpoint.path == "/api/share_links")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testShareLink() {
    let endpoint = Endpoint.shareLink(id: 42)
    #expect(endpoint.path == "/api/share_links/42")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testTrashActionEndpoint() {
    let endpoint = Endpoint.trash()
    #expect(endpoint.path == "/api/trash")
    #expect(endpoint.queryItems.isEmpty)
  }

  @Test func testTrash() {
    let endpoint = Endpoint.trash(page: 2, pageSize: 25)
    #expect(endpoint.path == "/api/trash")
    #expect(endpoint.queryItems.count == 2)
    #expect(endpoint.queryItems.contains { $0.name == "page" && $0.value == "2" })
    #expect(endpoint.queryItems.contains { $0.name == "page_size" && $0.value == "25" })
  }

  @Test func testTrashDefaultPageSize() {
    let endpoint = Endpoint.trash(page: 1)
    #expect(endpoint.queryItems.contains { $0.name == "page_size" })
  }

  // MARK: - URL Building Tests

  @Test func testURLBuilding() throws {
    let baseURL = try #require(URL(string: "https://example.com"))
    let endpoint = Endpoint(path: "/api/test", queryItems: [])
    let result = try #require(endpoint.url(url: baseURL))

    #expect(result.absoluteString == "https://example.com/api/test/")
  }

  @Test func testURLBuildingWithQueryItems() throws {
    let baseURL = try #require(URL(string: "https://example.com"))
    let endpoint = Endpoint(
      path: "/api/search",
      queryItems: [
        URLQueryItem(name: "q", value: "test"),
        URLQueryItem(name: "limit", value: "10"),
      ]
    )
    let result = try #require(endpoint.url(url: baseURL))

    #expect(result.absoluteString.contains("https://example.com/api/search"))
    #expect(result.absoluteString.contains("q=test"))
    #expect(result.absoluteString.contains("limit=10"))
  }

  @Test func testURLBuildingWithTrailingSlash() throws {
    let baseURL = try #require(URL(string: "https://example.com/"))
    let endpoint = Endpoint(path: "/api/test", queryItems: [])
    let result = try #require(endpoint.url(url: baseURL))

    // Trailing slash should be removed and double slashes normalized
    #expect(result.absoluteString == "https://example.com/api/test/")
  }

  @Test func testURLBuildingWithExistingPath() throws {
    let baseURL = try #require(URL(string: "https://example.com/base/path"))
    let endpoint = Endpoint(path: "/api/test", queryItems: [])
    let result = try #require(endpoint.url(url: baseURL))

    #expect(result.absoluteString.contains("/base/path/api/test"))
  }

  @Test func testURLBuildingWithSpecialCharacters() throws {
    let baseURL = try #require(URL(string: "https://example.com"))
    let endpoint = Endpoint(
      path: "/api/search",
      queryItems: [URLQueryItem(name: "term", value: "hello world")]
    )
    let result = try #require(endpoint.url(url: baseURL))

    // URLQueryItem should handle encoding
    #expect(result.absoluteString.contains("term=hello%20world"))
  }

  @Test func testURLBuildingWithEmptyQueryItems() throws {
    let baseURL = try #require(URL(string: "https://example.com"))
    let endpoint = Endpoint(path: "/api/test", queryItems: [])
    let result = try #require(endpoint.url(url: baseURL))

    #expect(!result.absoluteString.contains("?"))
  }

  @Test func testURLBuildingPreservesSchemeAndHost() throws {
    let baseURL = try #require(URL(string: "http://localhost:8000"))
    let endpoint = Endpoint(path: "/api/test", queryItems: [])
    let result = try #require(endpoint.url(url: baseURL))

    #expect(result.scheme == "http")
    #expect(result.host == "localhost")
    #expect(result.port == 8000)
  }
}
