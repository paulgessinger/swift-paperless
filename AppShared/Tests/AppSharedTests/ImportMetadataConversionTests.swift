import DataModel
import Foundation
import Persistence
import Testing

@testable import AppShared

@Suite("Import metadata conversion")
struct ImportMetadataConversionTests {
  private let names = ImportElementNames(
    correspondents: [1: "Stadtwerke"], documentTypes: [2: "Invoice"], storagePaths: [3: "Default"],
    tags: [10: "Utilities", 11: "2026"], customFields: [20: "Amount"])

  @Test("A form document becomes metadata with ids and names, and back")
  func roundTrip() {
    var document = ProtoDocument(
      title: "Electricity bill", asn: 7, documentType: 2, correspondent: 1, tags: [10, 11],
      created: Date(timeIntervalSinceReferenceDate: 1000), storagePath: 3)
    document.customFields = CustomFieldRawEntryList([
      CustomFieldRawEntry(field: 20, value: .string("12.50"))
    ])

    let metadata = PendingImportMetadata(
      document: document, useOriginalFilename: true, names: names)

    #expect(metadata.correspondent == .init(id: 1, name: "Stadtwerke"))
    #expect(metadata.documentType == .init(id: 2, name: "Invoice"))
    #expect(metadata.storagePath == .init(id: 3, name: "Default"))
    #expect(metadata.tags.map(\.name) == ["Utilities", "2026"])
    #expect(metadata.customFields.map(\.field.name) == ["Amount"])
    #expect(metadata.useOriginalFilename)

    let pending = PendingImport(
      record: PendingImportRecord(serverId: UUID(), origin: .app, metadata: metadata), files: [])
    #expect(pending.protoDocument == document)
  }

  @Test("An element the store no longer has keeps the name it was stored with")
  func keepsPreviousName() {
    let previous = PendingImportMetadata(
      correspondent: .init(id: 99, name: "Gone GmbH"), tags: [.init(id: 98, name: "Old")])
    let document = ProtoDocument(correspondent: 99, tags: [98, 97], created: nil)

    let metadata = PendingImportMetadata(
      document: document, useOriginalFilename: false, names: names, previous: previous)

    #expect(metadata.correspondent?.name == "Gone GmbH")
    #expect(metadata.tags.map(\.name) == ["Old", "#97"])
  }

  @Test("New imports start with the remembered choices and the default tags that exist")
  func defaults() throws {
    let suite = "import-defaults-\(UUID().uuidString)"
    let userDefaults = try #require(UserDefaults(suiteName: suite))
    defer { userDefaults.removePersistentDomain(forName: suite) }
    let defaults = ImportDefaults(defaults: userDefaults)
    let now = Date(timeIntervalSinceReferenceDate: 5000)

    var metadata = defaults.metadata(tags: [10, 55], names: names, now: now)
    #expect(metadata.created == now)
    #expect(metadata.tags == [.init(id: 10, name: "Utilities")])
    #expect(!metadata.useOriginalFilename)
    #expect(metadata.title.isEmpty)

    defaults.includesCreated = false
    defaults.useOriginalFilename = true
    metadata = defaults.metadata(tags: [], names: names, now: now)
    #expect(metadata.created == nil)
    #expect(metadata.useOriginalFilename)
  }
}
