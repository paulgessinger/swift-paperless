import Foundation
import Persistence
import Testing

@testable import AppShared

@Suite("Import description")
struct ImportDescriptionTests {
  private func pending(
    title: String = "", files: [(String, String, Int64, Int?)] = [("Notes.DOCX", "x", 10, nil)],
    _ configure: (inout PendingImportRecord) -> Void = { _ in }
  ) -> PendingImport {
    var record = PendingImportRecord(
      serverId: UUID(), origin: .app, metadata: PendingImportMetadata(title: title))
    configure(&record)
    return PendingImport(
      record: record,
      files: files.enumerated().map { index, file in
        PendingImportFileRecord(
          importId: record.id, position: index, originalFilename: file.0, storedName: "f",
          byteSize: file.2, pageCount: file.3, type: file.1)
      })
  }

  @Test("An import without an error has no failure reason")
  func noFailure() {
    #expect(ImportFailureReason(pending()) == nil)
  }

  @Test(
    "The error kinds map to their reasons",
    arguments: [
      (PendingImportRecord.ErrorKind.connectivity, ImportFailureReason.noConnection),
      (.unauthorized, .signIn), (.unknownOutcome, .noAnswer), (.preparation, .preparation),
      (.processing, .processing),
    ])
  func kinds(kind: PendingImportRecord.ErrorKind, reason: ImportFailureReason) {
    #expect(ImportFailureReason(pending { $0.errorKind = kind }) == reason)
  }

  @Test("A 400 that names the file type is an unsupported type with the file's extension")
  func unsupportedType() {
    let refused = pending {
      $0.errorKind = .http
      $0.errorStatus = 400
      $0.errorMessage = "File type application/msword not supported"
    }
    #expect(ImportFailureReason(refused) == .unsupportedType("docx"))
  }

  @Test("Other statuses keep their code, and 413 is a file too large")
  func statuses() {
    let invalid = pending {
      $0.errorKind = .http
      $0.errorStatus = 400
      $0.errorMessage = "Archive serial number already exists"
    }
    #expect(ImportFailureReason(invalid) == .serverStatus(400))
    let large = pending {
      $0.errorKind = .http
      $0.errorStatus = 413
    }
    #expect(ImportFailureReason(large) == .tooLarge)
  }

  @Test("A duplicate carries the existing document")
  func duplicate() {
    let rejected = pending {
      $0.errorKind = .duplicate
      $0.duplicateOf = 1482
    }
    #expect(ImportFailureReason(rejected) == .duplicate(of: 1482))
  }

  @Test("The title falls back to the first file's name")
  func displayTitle() {
    #expect(pending(title: "  ").displayTitle == "Notes.DOCX")
    #expect(pending(title: "Meeting notes").displayTitle == "Meeting notes")
  }

  @Test("Size and pages add up over the files, and pages are unknown if one is")
  func totals() {
    let images = pending(files: [
      ("a.jpg", "public.jpeg", 100, 1), ("b.png", "public.png", 50, 1),
    ])
    #expect(images.byteSize == 150)
    #expect(images.pageCount == 2)
    #expect(images.isImagesOnly)
    let mixed = pending(files: [
      ("a.pdf", "com.adobe.pdf", 100, 3),
      ("b.docx", "org.openxmlformats.wordprocessingml.document", 5, nil),
    ])
    #expect(mixed.pageCount == nil)
    #expect(!mixed.isImagesOnly)
  }
}
