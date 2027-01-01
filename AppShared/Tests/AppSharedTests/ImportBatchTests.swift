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

  @Test("An image of several pages stays a document of its own")
  func multipageImage() async throws {
    let harness = try ImportHarness()
    let sources =
      try images(harness, "a.jpg") + [
        ImportSource(url: try ImportFixtures.tiff("b.tiff", pages: 3, in: harness.fixtures))
      ]
    #expect(!ImportGrouping.canCombine(sources))

    let drafts = try await harness.store.createDrafts(
      documents: ImportGrouping.documents(for: sources, combineImages: true),
      serverID: harness.server, origin: .app)
    #expect(drafts.map(\.pageCount) == [1, 3])
    #expect(!ImportStore.canCombine(drafts))
    await #expect(throws: ImportBatchError.notImages) {
      try await harness.store.combine(drafts.map(\.id))
    }
  }

  @Test("A share creates its drafts at once, with shared metadata and a title each")
  func sharedMetadata() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf", "c.pdf")
    let shared = PendingImportMetadata(
      title: "ignored", correspondent: .init(id: 4, name: "ACME"),
      tags: [.init(id: 1, name: "Inbox")])

    try await harness.store.applyShared(
      changesFrom: PendingImportMetadata(), to: shared,
      titles: [drafts[0].id: "First", drafts[2].id: "Third"], drafts: drafts.map(\.id),
      of: harness.server)

    let stored = try await harness.database.pendingImports()
    #expect(stored.map(\.record.metadata.title) == ["First", "b", "Third"])
    #expect(stored.allSatisfy { $0.record.metadata.correspondent?.name == "ACME" })
    #expect(stored.allSatisfy { $0.record.metadata.tags.map(\.id) == [1] })
    #expect(Set(stored.map(\.record.batchId)).count == 1)
  }

  @Test("Fields count as differing where the drafts do not all have the same value")
  func differingFields() {
    let bank = PendingImportMetadata.Reference(id: 4, name: "Bank")
    let amount = PendingImportMetadata.Reference(id: 7, name: "Amount")
    let first = PendingImportMetadata(
      correspondent: bank, documentType: .init(id: 2, name: "Invoice"),
      tags: [.init(id: 1, name: "Inbox"), .init(id: 3, name: "Tax")],
      customFields: [.init(field: amount, value: .integer(5))])
    var second = first
    second.documentType = nil
    second.tags.reverse()
    second.customFields = []

    #expect(PendingImportMetadata.differing(in: [first, first]).isEmpty)
    #expect(
      PendingImportMetadata.differing(in: [first, second]) == [.documentType, .customField(7)])
  }

  @Test("Editing together changes what was edited and keeps what each draft has of its own")
  func sharedChanges() {
    let invoice = PendingImportMetadata.Reference(id: 1, name: "Invoice")
    let inbox = PendingImportMetadata.Reference(id: 2, name: "Inbox")
    let own = PendingImportMetadata.Reference(id: 3, name: "Own")
    let added = PendingImportMetadata.Reference(id: 4, name: "Added")
    let amount = PendingImportMetadata.CustomFieldValue(
      field: .init(id: 5, name: "Amount"), value: .string("1"))
    let drafts = [
      PendingImportMetadata(
        title: "A", asn: 7, documentType: invoice, tags: [inbox, own], customFields: [amount],
        useOriginalFilename: true),
      PendingImportMetadata(title: "B", documentType: invoice, tags: [inbox]),
    ]

    let common = PendingImportMetadata.common(to: drafts)
    #expect(common == PendingImportMetadata(documentType: invoice, tags: [inbox]))

    var edited = common
    edited.documentType = nil
    edited.correspondent = .init(id: 6, name: "ACME")
    edited.tags = [added]
    let result = drafts.map { draft in
      var draft = draft
      draft.apply(changesFrom: common, to: edited)
      return draft
    }

    #expect(
      result[0]
        == PendingImportMetadata(
          title: "A", asn: 7, correspondent: edited.correspondent, tags: [own, added],
          customFields: [amount], useOriginalFilename: true))
    #expect(
      result[1]
        == PendingImportMetadata(
          title: "B", correspondent: edited.correspondent, tags: [added]))
  }

  @Test("Shared metadata is refused as a whole if one import is no longer a draft")
  func sharedMetadataNeedsDrafts() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf")
    try await harness.store.enqueue([drafts[1].id], of: harness.server)

    await #expect(throws: ImportTransitionError.notADraft(.queued)) {
      try await harness.store.applyShared(
        changesFrom: PendingImportMetadata(), to: PendingImportMetadata(asn: 5),
        drafts: drafts.map(\.id), of: harness.server)
    }
    #expect(try await harness.database.pendingImport(id: drafts[0].id)?.record.metadata.asn == nil)
  }

  @Test("Moving drafts to another server drops what refers to the old one")
  func move() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf")
    let created = Date(timeIntervalSince1970: 1_000_000)
    let element = PendingImportMetadata.Reference(id: 4, name: "Old")
    try await harness.store.updateMetadata(id: drafts[0].id, of: harness.server) {
      $0 = PendingImportMetadata(
        title: "A", asn: 7, created: created, correspondent: element, documentType: element,
        storagePath: element, tags: [element],
        customFields: [.init(field: element, value: .integer(5))], useOriginalFilename: true)
    }
    let inbox = PendingImportMetadata.Reference(id: 1, name: "Inbox")

    try await harness.store.move(drafts.map(\.id), to: harness.other, tags: [inbox])

    let moved = try await harness.database.pendingImports()
    #expect(moved.allSatisfy { $0.record.serverId == harness.other })
    #expect(
      moved.map(\.record.metadata) == [
        PendingImportMetadata(
          title: "A", created: created, tags: [inbox], useOriginalFilename: true),
        PendingImportMetadata(title: "b", tags: [inbox]),
      ])
  }

  @Test("A form opened before a draft was moved cannot write to it or save it")
  func moveEndsOtherEdits() async throws {
    let harness = try ImportHarness()
    let id = try await harness.drafts("a.pdf")[0].id
    let moved = try await harness.store.move([id], to: harness.other, tags: [])

    await #expect(throws: ImportTransitionError.movedToOtherServer) {
      try await harness.store.updateMetadata(id: id, of: harness.server) { $0.asn = 5 }
    }
    await #expect(throws: ImportTransitionError.movedToOtherServer) {
      try await harness.store.applyShared(
        changesFrom: PendingImportMetadata(), to: PendingImportMetadata(asn: 5), drafts: [id],
        of: harness.server)
    }
    await #expect(throws: ImportTransitionError.movedToOtherServer) {
      try await harness.store.enqueue([id], of: harness.server)
    }
    #expect(try await harness.database.pendingImport(id: id)?.record == moved[0])
  }

  @Test("Drafts stay on their server if one was saved for upload")
  func moveNeedsDrafts() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf")
    try await harness.store.enqueue([drafts[1].id], of: harness.server)

    await #expect(throws: ImportTransitionError.notADraft(.queued)) {
      try await harness.store.move(drafts.map(\.id), to: harness.other, tags: [])
    }
    let stored = try await harness.database.pendingImports()
    #expect(stored.allSatisfy { $0.record.serverId == harness.server })
  }

  @Test("Of a set, the drafts are discarded and what was saved meanwhile is kept")
  func keepOrDiscard() async throws {
    let harness = try ImportHarness()
    let drafts = try await harness.drafts("a.pdf", "b.pdf", "c.pdf")
    try await harness.store.enqueue([drafts[1].id], of: harness.server)

    // "Keep N for later" is leaving them; "Discard N" is this.
    let discarded = try await harness.store.discard(drafts.map(\.id), in: [.draft])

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

  @Test("Splitting gives each draft back what it had, with the changes made while combined")
  func splitRestores() async throws {
    let harness = try ImportHarness()
    let bank = PendingImportMetadata.Reference(id: 4, name: "Bank")
    let inbox = PendingImportMetadata.Reference(id: 1, name: "Inbox")
    let own = PendingImportMetadata.Reference(id: 2, name: "Own")
    var drafts = try await harness.store.createDrafts(
      documents: try images(harness, "p1.jpg", "p2.jpg").map { [$0] },
      serverID: harness.server, origin: .app, metadata: PendingImportMetadata(tags: [inbox]))
    drafts[1].record = try await harness.store.updateMetadata(id: drafts[1].id, of: harness.server)
    {
      $0.title = "Second"
      $0.asn = 7
      $0.tags.append(own)
    }

    let combined = try await harness.store.combine(drafts.map(\.id))
    let combination = try #require(ImportCombination(of: drafts, as: combined))
    try await harness.store.updateMetadata(id: combined.id, of: harness.server) {
      $0.title = "Both"
      $0.asn = 9
      $0.correspondent = bank
      $0.tags = []
    }
    let parts = try await harness.store.split(combined.id, restoring: combination)

    #expect(
      parts.map(\.record.metadata) == [
        PendingImportMetadata(title: "p1", asn: 9, correspondent: bank),
        PendingImportMetadata(title: "Second", asn: 7, correspondent: bank, tags: [own]),
      ])
  }

  @Test(
    "Photos moved while combined get back their titles and dates, and nothing of the old server")
  func splitAfterMove() async throws {
    let harness = try ImportHarness()
    let element = PendingImportMetadata.Reference(id: 4, name: "Old")
    let inbox = PendingImportMetadata.Reference(id: 1, name: "Inbox")
    let created = Date(timeIntervalSince1970: 1_000_000)
    var drafts = try await harness.store.createDrafts(
      documents: try images(harness, "p1.jpg", "p2.jpg").map { [$0] },
      serverID: harness.server, origin: .app)
    drafts[1].record = try await harness.store.updateMetadata(
      id: drafts[1].id, of: harness.server
    ) {
      $0 = PendingImportMetadata(
        title: "Second", asn: 7, created: created, correspondent: element, tags: [element])
    }
    let combined = try await harness.store.combine(drafts.map(\.id))
    var combination = try #require(ImportCombination(of: drafts, as: combined))

    try await harness.store.move([combined.id], to: harness.other, tags: [inbox])
    combination.move(tags: [inbox])
    let parts = try await harness.store.split(combined.id, restoring: combination)

    #expect(parts.allSatisfy { $0.record.serverId == harness.other })
    #expect(
      parts.map(\.record.metadata) == [
        PendingImportMetadata(title: "p1", tags: [inbox]),
        PendingImportMetadata(title: "Second", created: created, tags: [inbox]),
      ])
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

    try await harness.store.enqueue([photos[1].id], of: harness.server)
    await #expect(throws: PendingImportError.unexpectedState(photos[1].id, .queued)) {
      try await harness.store.combine(photos.map(\.id))
    }
    // Nothing moved: both imports and their files are as before.
    #expect(try await harness.database.pendingImports().count == 4)
    #expect(photos.allSatisfy(harness.exists))
    #expect(try await harness.store.removeOrphanedFiles().isEmpty)
  }
}
