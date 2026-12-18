import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared
@testable import DataModel

/// The document sweep refetches cached documents whose attributes changed on
/// the server without a newer `modified`, which the delta cannot see.
@MainActor
@Suite
struct DocumentAttributeReconcileTests {
  private static let watermark = Date(timeIntervalSince1970: 1000)
  private static let modified = Date(timeIntervalSince1970: 500.123456)

  private static func entry(_ field: UInt, _ value: CustomFieldRawValue) -> CustomFieldRawEntry {
    CustomFieldRawEntry(field: field, value: value)
  }

  /// A document the delta leaves alone: its `modified` is below the watermark.
  private static func old(
    _ id: UInt, owner: Owner = .user(StoreHarness.user.id), tags: [UInt] = [3, 1, 2],
    fields: [CustomFieldRawEntry] = []
  ) -> Document {
    Document(
      id: id, title: "document \(id)", documentType: 4, correspondent: 5,
      created: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1000)), tags: tags,
      modified: modified, storagePath: 6, owner: owner,
      customFields: CustomFieldRawEntryList(fields))
  }

  private static let everyValue = [
    entry(1, .string("hello")), entry(2, .string("2024-05-06")), entry(3, .boolean(true)),
    entry(4, .integer(42)), entry(5, .float(3.0)), entry(6, .float(7.25)),
    entry(7, .string("EUR12.50")), entry(8, .idList([2])), entry(9, .none),
  ]

  /// A seeded harness whose server and cache both hold `documents`, with the
  /// watermark above them and no comparison recorded.
  private static func harness(_ documents: [Document]) async throws -> StoreHarness {
    let harness = try await StoreHarness.make()
    for document in documents {
      _ = try await harness.transient.update(document: document)
    }
    let stored = StoredConnection(
      id: harness.serverID, url: URL(string: "https://paperless.example.com/api/")!,
      extraHeaders: [], user: StoreHarness.user)
    await harness.session.sync(stored: stored, phases: [.seed])
    try await harness.database.setDeltaWatermark(watermark, serverID: harness.serverID)
    return harness
  }

  private static func cached(_ harness: StoreHarness, _ id: UInt) async throws -> Document? {
    try await harness.database.document(serverID: harness.serverID, id: id)
  }

  private static func comparedAt(_ harness: StoreHarness) async throws -> Date? {
    try await harness.database.attributesComparedAt(serverID: harness.serverID)
  }

  /// The names of the transient's requests.
  private actor RequestLog {
    private(set) var names: [String] = []
    func record(_ name: String) { names.append(name) }
    func count(_ name: String) -> Int { names.filter { $0 == name }.count }
  }

  private static func log(_ harness: StoreHarness) -> RequestLog {
    let requests = RequestLog()
    harness.transient.onRequest = { name in await requests.record(name) }
    return requests
  }

  @Test(
    "A reference removed on the server without a new modified leaves the cached row",
    arguments: ["tag", "correspondent", "documentType", "storagePath", "customField"])
  func removedReference(_ what: String) async throws {
    let before = Self.old(1, fields: Self.everyValue)
    let harness = try await Self.harness([before, Self.old(2)])
    #expect(try await Self.cached(harness, 1)?.tags == [3, 1, 2])

    // As the server leaves the document after deleting the element; the fake
    // does not cascade.
    var after = before
    switch what {
    case "tag": after.tags = [3, 2]
    case "correspondent": after.correspondent = nil
    case "documentType": after.documentType = nil
    case "storagePath": after.storagePath = nil
    case "customField": after.customFields.values.removeAll { $0.field == 4 }
    default: Issue.record("unknown case \(what)")
    }
    _ = try await harness.transient.update(document: after)

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    let cached = try #require(try await Self.cached(harness, 1))
    #expect(cached.tags == after.tags)
    #expect(cached.correspondent == after.correspondent)
    #expect(cached.documentType == after.documentType)
    #expect(cached.storagePath == after.storagePath)
    #expect(cached.customFields.map(\.field) == after.customFields.map(\.field))
    #expect(cached.modified == before.modified)
  }

  @Test("A document changed on the server without a new modified updates the cached row")
  func changedWithoutModified() async throws {
    let harness = try await Self.harness([Self.old(1, fields: Self.everyValue), Self.old(2)])
    var after = Self.old(1, owner: .user(9), tags: [3, 1, 2, 8], fields: Self.everyValue)
    after.title = "renamed"
    after.customFields.values[3].value = .integer(43)
    _ = try await harness.transient.update(document: after)
    let requests = Self.log(harness)

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    let cached = try #require(try await Self.cached(harness, 1))
    #expect(cached.title == "renamed")
    #expect(cached.owner == .user(9))
    #expect(cached.tags == [3, 1, 2, 8])
    #expect(cached.customFields[3].value == .integer(43))
    // Document 2 is unchanged and shares the request with nothing.
    #expect(await requests.count("documentsByID") == 1)
    let run = try #require(try await harness.database.syncRuns().first { $0.step == "reconcile" })
    #expect(run.message == "1 rows differed")
  }

  @Test("An unchanged library causes no document refetch")
  func unchangedLibrary() async throws {
    let documents = [
      Self.old(1, fields: Self.everyValue),
      Self.old(2, owner: .unset),
      Self.old(3, owner: .none, tags: []),
      Self.old(4, tags: [9, 8, 7], fields: Array(Self.everyValue.prefix(3))),
    ]
    let harness = try await Self.harness(documents)
    // The server orders tags by name, so renaming one reorders them, and
    // nothing fixes the order of custom fields either.
    var reordered = documents[3]
    reordered.tags = [7, 9, 8]
    reordered.customFields.values.reverse()
    _ = try await harness.transient.update(document: reordered)
    let requests = Self.log(harness)
    let before = Date()

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(await requests.count("documentAttributes") == 1)
    #expect(await requests.count("documentsByID") == 0)
    #expect(try await Self.cached(harness, 4)?.tags == [9, 8, 7])
    let run = try #require(try await harness.database.syncRuns().first { $0.step == "reconcile" })
    #expect(run.message == nil)
    let comparedAt = try #require(try await Self.comparedAt(harness))
    #expect(comparedAt >= before)
  }

  @Test("A pass within the interval of a comparison lists ids, not attributes")
  func comparesOncePerInterval() async throws {
    let harness = try await Self.harness([Self.old(1), Self.old(2)])
    #expect(await harness.session.reconcileDocuments(force: true).isClean)
    var changed = Self.old(1)
    changed.tags = [3]
    _ = try await harness.transient.update(document: changed)
    // Deleted and unknown documents are still found from the id list.
    try await harness.transient.delete(document: Self.old(2))
    _ = try await harness.transient.update(document: Self.old(3))
    let requests = Self.log(harness)

    #expect(await harness.session.reconcileDocuments(force: true).isClean)

    #expect(await requests.count("documentAttributes") == 0)
    #expect(try await Self.cached(harness, 1)?.tags == [3, 1, 2])
    #expect(try await Self.cached(harness, 2) == nil)
    #expect(try await Self.cached(harness, 3) != nil)

    let due = Date().addingTimeInterval(-DocumentSweepPolicy.attributeComparisonInterval)
    try await harness.database.setAttributesComparedAt(due, serverID: harness.serverID)

    #expect(await harness.session.reconcileDocuments(force: true).isClean)

    #expect(await requests.count("documentAttributes") == 1)
    #expect(try await Self.cached(harness, 1)?.tags == [3])
  }

  @Test("A comparison that fails is not recorded, and the next pass compares")
  func failedComparison() async throws {
    let harness = try await Self.harness([Self.old(1), Self.old(2)])
    try await harness.transient.delete(document: Self.old(2))
    var changed = Self.old(1)
    changed.correspondent = nil
    _ = try await harness.transient.update(document: changed)
    harness.transient.documentAttributesError = URLError(.timedOut)

    #expect(await harness.session.reconcileDocuments(force: true).failed)

    #expect(try await Self.comparedAt(harness) == nil)
    #expect(try await Self.cached(harness, 1)?.correspondent == 5)
    // The id sweep ran all the same.
    #expect(try await Self.cached(harness, 2) == nil)

    harness.transient.documentAttributesError = nil
    #expect(await harness.session.reconcileDocuments(force: true).isClean)

    #expect(try await Self.comparedAt(harness) != nil)
    #expect(try await Self.cached(harness, 1)?.correspondent == nil)
  }

  @Test("A comparison whose refetch is cut short is not recorded")
  func interruptedRefetch() async throws {
    let ids: ClosedRange<UInt> = 1...150
    let harness = try await Self.harness(ids.map { Self.old($0) })
    for id in ids {
      var changed = Self.old(id)
      changed.correspondent = nil
      _ = try await harness.transient.update(document: changed)
    }
    let backend = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)
    let requests = Self.log(harness)
    let task = Task { try await backend.reconcileDocumentIDs() }
    // During the second and last request of the refetch.
    harness.transient.onRequest = { name in
      await requests.record(name)
      if await requests.count("documentsByID") == 2 { task.cancel() }
    }

    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try await Self.comparedAt(harness) == nil)

    harness.transient.onRequest = nil
    #expect(try await backend.reconcileDocumentIDs() <= 150)
    #expect(try await Self.comparedAt(harness) != nil)
    #expect(try await Self.cached(harness, 150)?.correspondent == nil)
  }

  @Test("The sweep runs after a delta that failed")
  func sweepsAfterFailedDelta() async throws {
    let harness = try await Self.harness([Self.old(1)])
    var changed = Self.old(1)
    changed.correspondent = nil
    _ = try await harness.transient.update(document: changed)
    harness.transient.modifiedAfterError = URLError(.timedOut)

    #expect(await harness.session.reconcileDocuments(force: true).failed)

    #expect(try await Self.cached(harness, 1)?.correspondent == nil)
    #expect(try await Self.comparedAt(harness) != nil)
  }

  @Test("Documents with a new modified are fetched by the delta alone")
  func deltaFirst() async throws {
    let harness = try await Self.harness([Self.old(1), Self.old(2), Self.old(3)])
    // As after a bulk edit on the server.
    for id: UInt in [1, 2] {
      var edited = Self.old(id, tags: [8])
      edited.modified = Self.watermark.addingTimeInterval(10)
      _ = try await harness.transient.update(document: edited)
    }
    let requests = Self.log(harness)

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(try await Self.cached(harness, 1)?.tags == [8])
    #expect(try await Self.cached(harness, 2)?.tags == [8])
    // The sweep compared after the delta and found nothing left to fetch.
    #expect(await requests.count("documentAttributes") == 1)
    #expect(await requests.count("documentsByID") == 0)
    let run = try #require(try await harness.database.syncRuns().first { $0.step == "reconcile" })
    #expect(run.message == nil)
  }

  @Test("A differing document deleted before its refetch does not fail the sweep")
  func toleratesDeletionDuringRefetch() async throws {
    let harness = try await Self.harness([Self.old(1), Self.old(2)])
    var edited = Self.old(1)
    edited.correspondent = nil
    let changed = edited
    _ = try await harness.transient.update(document: changed)
    let transient = harness.transient
    // The list is read from a snapshot taken before its first request.
    transient.onRequest = { name in
      guard name == "fetch" else { return }
      try? await transient.delete(document: changed)
    }

    let backend = CachingRepository(
      wrapping: harness.transient, database: harness.database, serverID: harness.serverID)
    let differing = try await backend.reconcileDocumentIDs()

    #expect(differing == 1)
    // The row stays until the next sweep finds the document unlisted.
    #expect(try await Self.cached(harness, 1)?.correspondent == 5)
  }

  @Test("Rows are compared before the seed has finished, too")
  func comparesBeforeSeed() async throws {
    let harness = try await StoreHarness.make(documents: [Self.old(1)])
    var changed = Self.old(1)
    changed.tags = [3]
    _ = try await harness.transient.update(document: changed)
    _ = try await harness.transient.update(document: Self.old(2))
    try await harness.database.setDeltaWatermark(Self.watermark, serverID: harness.serverID)

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(try await Self.cached(harness, 1)?.tags == [3])
    // Unknown documents still wait for the seed.
    #expect(try await Self.cached(harness, 2) == nil)
  }
}
