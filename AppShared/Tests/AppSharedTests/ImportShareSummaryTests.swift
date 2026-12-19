import Foundation
import Persistence
import Testing

@testable import AppShared

@Suite("Import share summary")
struct ImportShareSummaryTests {
  private let server = UUID()

  private func pending(_ state: PendingImportRecord.State, bytes: Int64 = 100) -> PendingImport {
    var record = PendingImportRecord(
      serverId: server, origin: .shareExtension, metadata: PendingImportMetadata(title: "t"))
    record.state = state
    return PendingImport(
      record: record,
      files: [
        PendingImportFileRecord(
          importId: record.id, position: 0, originalFilename: "a.pdf", storedName: "f",
          byteSize: bytes, pageCount: nil, type: "com.adobe.pdf")
      ])
  }

  @Test("Accepted imports count as uploaded, the rest is left to the app")
  func counts() {
    let imports = [pending(.accepted), pending(.queued), pending(.failed), pending(.uploading)]
    let summary = ImportShareSummary(
      ids: imports.map(\.id), snapshot: ImportActivitySnapshot(imports: imports))
    #expect(summary.items.map(\.pending?.id) == imports.map(\.id))
    #expect(summary.uploaded == 1)
    #expect(summary.unfinished == 3)
    #expect(!summary.isComplete)
  }

  @Test("It is complete once the server has every import, and never when empty")
  func complete() {
    let imports = [pending(.accepted), pending(.consumed)]
    let snapshot = ImportActivitySnapshot(imports: imports)
    #expect(ImportShareSummary(ids: imports.map(\.id), snapshot: snapshot).isComplete)
    #expect(!ImportShareSummary(ids: [UUID()], snapshot: snapshot).isComplete)
  }

  @Test("Bytes count an accepted import in full and an upload by what was sent")
  func bytes() {
    let done = pending(.accepted, bytes: 100)
    let sending = pending(.uploading, bytes: 200)
    let waiting = pending(.queued, bytes: 50)
    let snapshot = ImportActivitySnapshot(
      imports: [done, sending, waiting],
      progress: [
        sending.id: ImportUploadEngine.Progress(
          importID: sending.id, serverID: server, sentBytes: 120, totalBytes: 240)
      ])
    let summary = ImportShareSummary(ids: [done.id, sending.id, waiting.id], snapshot: snapshot)
    #expect(summary.bytes.sent == 220)
    #expect(summary.bytes.total == 390)
  }
}
