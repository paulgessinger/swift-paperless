import Foundation
import Persistence
import Testing
import UniformTypeIdentifiers

@testable import AppShared

@Suite("Import batches")
struct ImportBatchTests {
  private func images(_ harness: ImportHarness, _ names: String...) throws -> [ImportSource] {
    try names.map {
      ImportSource(url: try ImportFixtures.image($0, type: .jpeg, in: harness.fixtures))
    }
  }

  @Test("Only an all-image selection can be combined; everything else is one document per file")
  func grouping() throws {
    let harness = try ImportHarness()
    let photos = try images(harness, "a.jpg", "b.jpg")
    let mixed = photos + [try harness.source("c.pdf")]

    #expect(ImportGrouping.canCombine(photos))
    #expect(!ImportGrouping.canCombine(mixed))
    #expect(!ImportGrouping.canCombine([photos[0]]))
    #expect(ImportGrouping.documents(for: photos, combineImages: true).map(\.count) == [2])
    #expect(ImportGrouping.documents(for: photos, combineImages: false).map(\.count) == [1, 1])
    #expect(ImportGrouping.documents(for: mixed, combineImages: true).map(\.count) == [1, 1, 1])
  }

  @Test("A share creates its drafts at once, with shared metadata and a title each")
  func sharedMetadata() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf", "c.pdf")
    let shared = PendingImportMetadata(
      title: "ignored", correspondent: .init(id: 4, name: "ACME"),
      tags: [.init(id: 1, name: "Inbox")], useOriginalFilename: true)

    try await harness.store.applyShared(
      shared, titles: [drafts[0].id: "First", drafts[2].id: "Third"], to: drafts.map(\.id))

    let stored = try await harness.database.pendingImports()
    #expect(stored.map(\.record.metadata.title) == ["First", "b", "Third"])
    #expect(stored.allSatisfy { $0.record.metadata.correspondent?.name == "ACME" })
    #expect(stored.allSatisfy { $0.record.metadata.tags.map(\.id) == [1] })
    #expect(stored.allSatisfy { $0.record.metadata.useOriginalFilename })
    #expect(Set(stored.map(\.record.batchId)).count == 1)
  }

  @Test("Shared metadata is refused as a whole if one import is no longer a draft")
  func sharedMetadataNeedsDrafts() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf")
    try await harness.store.enqueue([drafts[1].id])

    await #expect(throws: ImportTransitionError.notADraft(.queued)) {
      try await harness.store.applyShared(
        PendingImportMetadata(asn: 5), to: drafts.map(\.id))
    }
    #expect(try await harness.database.pendingImport(id: drafts[0].id)?.record.metadata.asn == nil)
  }

  @Test("Of a set, the drafts are discarded and what was saved meanwhile is kept")
  func keepOrDiscard() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf", "c.pdf")
    try await harness.store.enqueue([drafts[1].id])

    // "Keep N for later" is leaving them; "Discard N" is this.
    let discarded = try await harness.store.discardDrafts(drafts.map(\.id))

    #expect(Set(discarded) == [drafts[0].id, drafts[2].id])
    #expect(try await harness.database.pendingImports().map(\.id) == [drafts[1].id])
    #expect(!harness.exists(drafts[0]))
    #expect(harness.exists(drafts[1]))
  }

  @Test("Image drafts combine into one document and split back while they are drafts")
  func combineAndSplit() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.store.createDrafts(
      documents: try images(harness, "p1.jpg", "p2.jpg", "p3.jpg").map { [$0] },
      serverID: harness.server, origin: .shareExtension,
      metadata: PendingImportMetadata(tags: [.init(id: 2, name: "Scan")]))
    #expect(ImportStore.canCombine(drafts))

    let combined = try await harness.store.combine([drafts[2].id, drafts[0].id, drafts[1].id])

    #expect(combined.files.map(\.originalFilename) == ["p3.jpg", "p1.jpg", "p2.jpg"])
    #expect(combined.record.metadata.title == "p3")
    #expect(combined.record.batchId == drafts[0].record.batchId)
    #expect(try await harness.database.pendingImports() == [combined])
    #expect(drafts.allSatisfy { !harness.exists($0) })
    #expect(
      combined.files.allSatisfy {
        FileManager.default.fileExists(atPath: harness.store.files.url(for: $0).path)
      })
    #expect(try await harness.store.removeOrphanedFiles().isEmpty)

    let parts = try await harness.store.split(combined.id)

    #expect(parts.map(\.record.metadata.title) == ["p3", "p1", "p2"])
    #expect(parts.allSatisfy { $0.files.count == 1 && $0.record.state == .draft })
    #expect(parts.allSatisfy { $0.record.metadata.tags.map(\.name) == ["Scan"] })
    #expect(try await harness.database.pendingImports().map(\.id) == parts.map(\.id))
    #expect(!harness.exists(combined))
    #expect(parts.allSatisfy(harness.exists))
  }

  @Test("Combining refuses other files, other servers and imports already saved")
  func combineRefusals() async throws {
    let harness = try ImportHarness()
    let photos = try await harness.store.createDrafts(
      documents: try images(harness, "p1.jpg", "p2.jpg").map { [$0] },
      serverID: harness.server, origin: .app)
    let pdf = try await harness.drafts("a.pdf")[0]
    let foreign = try await harness.store.createDrafts(
      documents: [try images(harness, "p3.jpg")], serverID: harness.other, origin: .app)[0]

    await #expect(throws: ImportBatchError.notImages) {
      try await harness.store.combine([photos[0].id, pdf.id])
    }
    await #expect(throws: ImportBatchError.differentServers) {
      try await harness.store.combine([photos[0].id, foreign.id])
    }
    await #expect(throws: ImportBatchError.nothingToDo) {
      try await harness.store.split(pdf.id)
    }

    try await harness.store.enqueue([photos[1].id])
    await #expect(throws: PendingImportError.unexpectedState(photos[1].id, .queued)) {
      try await harness.store.combine(photos.map(\.id))
    }
    // Nothing moved: both imports and their files are as before.
    #expect(try await harness.database.pendingImports().count == 4)
    #expect(photos.allSatisfy(harness.exists))
    #expect(try await harness.store.removeOrphanedFiles().isEmpty)
  }
}
