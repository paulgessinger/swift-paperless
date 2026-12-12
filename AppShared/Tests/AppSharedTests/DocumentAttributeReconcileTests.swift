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
      created: Date(timeIntervalSince1970: 1000), tags: tags, modified: modified, storagePath: 6,
      owner: owner, customFields: CustomFieldRawEntryList(fields))
  }

  private static let everyValue = [
    entry(1, .string("hello")), entry(2, .string("2024-05-06")), entry(3, .boolean(true)),
    entry(4, .integer(42)), entry(5, .float(3.0)), entry(6, .float(7.25)),
    entry(7, .string("EUR12.50")), entry(8, .idList([2])), entry(9, .none),
  ]

  /// A seeded harness whose server and cache both hold `documents`, with the
  /// watermark above them.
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

  /// Counts the transient's requests for documents by id.
  private final class Refetches: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func note(_ name: String) {
      if name == "documents(ids:)" { lock.withLock { value += 1 } }
    }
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
    let refetches = Refetches()
    harness.transient.onRequest = { refetches.note($0) }

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    let cached = try #require(try await Self.cached(harness, 1))
    #expect(cached.title == "renamed")
    #expect(cached.owner == .user(9))
    #expect(cached.tags == [3, 1, 2, 8])
    #expect(cached.customFields[3].value == .integer(43))
    // Document 2 is unchanged and shares the request with nothing.
    #expect(refetches.count == 1)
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
    let refetches = Refetches()
    harness.transient.onRequest = { refetches.note($0) }

    let result = await harness.session.reconcileDocuments(force: true)

    #expect(result.isClean)
    #expect(refetches.count == 0)
    #expect(try await Self.cached(harness, 4)?.tags == [9, 8, 7])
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
    transient.onRequest = { name in
      guard name == "documents(ids:)" else { return }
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
