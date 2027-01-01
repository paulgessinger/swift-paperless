import CoreGraphics
import Foundation
import ImageIO
import Persistence
import Testing
import UniformTypeIdentifiers

@testable import AppShared

/// Files for the import tests, in a directory of their own.
enum ImportFixtures {
  static func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("ImportFixtures-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  static func store() throws -> ImportFileStore {
    try ImportFileStore(root: try directory().appendingPathComponent("Imports"))
  }

  static func file(_ name: String, bytes: Int = 16, in directory: URL) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data(repeating: 0x41, count: bytes).write(to: url)
    return url
  }

  /// An image of noise, which compresses badly: a PDF that stored the decoded
  /// pixels instead of the encoded file would be several times larger.
  static func image(
    _ name: String, type: UTType, width: Int = 320, height: Int = 200,
    orientation: CGImagePropertyOrientation? = nil, in directory: URL
  ) throws -> URL {
    var generator = SystemRandomNumberGenerator()
    var pixels = (0..<(width * height * 4)).map { _ in UInt8.random(in: 0...255, using: &generator)
    }
    let context = try #require(
      CGContext(
        data: &pixels, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try #require(context.makeImage())
    let url = directory.appendingPathComponent(name)
    let destination = try #require(
      CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
    if let orientation {
      properties[kCGImagePropertyOrientation] = orientation.rawValue
    }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return url
  }

  static func pdf(_ name: String, pages: Int, in directory: URL) throws -> URL {
    let url = directory.appendingPathComponent(name)
    var box = CGRect(x: 0, y: 0, width: 100, height: 100)
    let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
    for _ in 0..<pages {
      context.beginPage(mediaBox: &box)
      context.endPage()
    }
    context.closePDF()
    return url
  }
}

@Suite("Import file store")
struct ImportFileStoreTests {
  @Test("Ingest copies the sources and describes them in order")
  func ingest() throws {
    let fixtures = try ImportFixtures.directory()
    let store = try ImportFixtures.store()
    let pdf = try ImportFixtures.pdf("Rechnung.pdf", pages: 3, in: fixtures)
    let image = try ImportFixtures.image("IMG_1.png", type: .png, in: fixtures)
    let text = try ImportFixtures.file("notes.txt", bytes: 40, in: fixtures)
    let importID = UUID()

    let files = try store.ingest(
      [
        ImportSource(url: pdf), ImportSource(url: image, filename: "Photo.png"),
        ImportSource(url: text),
      ], importID: importID)

    #expect(files.map(\.position) == [0, 1, 2])
    #expect(files.map(\.originalFilename) == ["Rechnung.pdf", "Photo.png", "notes.txt"])
    #expect(files.map(\.pageCount) == [3, 1, nil])
    #expect(files.map(\.type) == ["com.adobe.pdf", "public.png", "public.plain-text"])
    #expect(files[2].byteSize == 40)
    for file in files {
      #expect(file.importId == importID)
      #expect(FileManager.default.fileExists(atPath: store.url(for: file).path))
    }
    // The originals stay where they were.
    #expect(FileManager.default.fileExists(atPath: pdf.path))
  }

  @Test("A failed ingest leaves no directory behind")
  func ingestFailure() throws {
    let fixtures = try ImportFixtures.directory()
    let store = try ImportFixtures.store()
    let importID = UUID()

    #expect(throws: (any Error).self) {
      try store.ingest(
        [
          ImportSource(url: try ImportFixtures.file("a.txt", in: fixtures)),
          ImportSource(url: fixtures.appendingPathComponent("missing.pdf")),
        ], importID: importID)
    }
    #expect(!FileManager.default.fileExists(atPath: store.directory(for: importID).path))
  }

  @Test("Adopted files survive the removal of the import they came from")
  func adopt() throws {
    let fixtures = try ImportFixtures.directory()
    let store = try ImportFixtures.store()
    let first = try store.ingest(
      [ImportSource(url: try ImportFixtures.file("a.jpg", in: fixtures))], importID: UUID())
    let second = try store.ingest(
      [ImportSource(url: try ImportFixtures.file("b.jpg", in: fixtures))], importID: UUID())
    let merged = UUID()

    let adopted = try store.adopt(second + first, importID: merged)
    store.remove(importID: first[0].importId)
    store.remove(importID: second[0].importId)

    #expect(adopted.map(\.originalFilename) == ["b.jpg", "a.jpg"])
    #expect(adopted.map(\.position) == [0, 1])
    #expect(adopted.allSatisfy { $0.importId == merged })
    #expect(adopted.allSatisfy { FileManager.default.fileExists(atPath: store.url(for: $0).path) })
  }

  @Test("Orphans go, kept imports and fresh incoming directories stay")
  func removeOrphans() async throws {
    let fixtures = try ImportFixtures.directory()
    let store = try ImportFixtures.store()
    let source = [ImportSource(url: try ImportFixtures.file("a.txt", in: fixtures))]
    let kept = UUID()
    let orphan = UUID()
    let incoming = UUID()
    for id in [kept, orphan] {
      _ = try store.ingest(source, importID: id)
      store.finishIngest(importID: id)
    }
    _ = try store.ingest(source, importID: incoming)

    #expect(await store.removeOrphans(keeping: { [kept] }) == [orphan])
    #expect(FileManager.default.fileExists(atPath: store.directory(for: kept).path))
    #expect(FileManager.default.fileExists(atPath: store.directory(for: incoming).path))

    // A marker older than the grace period no longer protects its directory.
    let later = Date.now.addingTimeInterval(ImportFileStore.incomingGrace + 1)
    #expect(await store.removeOrphans(keeping: { [kept] }, now: later) == [incoming])
  }
}

@Suite("Import PDF builder")
struct ImportPDFBuilderTests {
  @Test("Images become pages in order, at their upright size")
  func pages() throws {
    let fixtures = try ImportFixtures.directory()
    let images = [
      try ImportFixtures.image("a.jpg", type: .jpeg, in: fixtures),
      try ImportFixtures.image("b.png", type: .png, width: 100, height: 50, in: fixtures),
      try ImportFixtures.image("c.jpg", type: .jpeg, orientation: .right, in: fixtures),
      try ImportFixtures.image("d.tiff", type: .tiff, width: 64, height: 64, in: fixtures),
    ]
    let output = fixtures.appendingPathComponent("out.pdf")

    try ImportPDFBuilder.build(images: images, to: output)

    let document = try #require(CGPDFDocument(output as CFURL))
    let sizes = (1...document.numberOfPages).map {
      document.page(at: $0)!.getBoxRect(.mediaBox).size
    }
    #expect(
      sizes == [
        CGSize(width: 320, height: 200), CGSize(width: 100, height: 50),
        CGSize(width: 200, height: 320), CGSize(width: 64, height: 64),
      ])
  }

  @Test("A JPEG is embedded as it is, not as decoded pixels")
  func embedsJPEG() throws {
    let fixtures = try ImportFixtures.directory()
    let image = try ImportFixtures.image(
      "noise.jpg", type: .jpeg, width: 800, height: 600, in: fixtures)
    let output = fixtures.appendingPathComponent("out.pdf")

    try ImportPDFBuilder.build(images: [image], to: output)

    let jpegSize = try #require(try image.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    let pdfSize = try #require(try output.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    // 800 × 600 × 3 bytes of noise do not compress losslessly.
    #expect(jpegSize < 800 * 600 * 3 / 2)
    #expect(pdfSize < jpegSize + 16_384)
  }

  @Test("A file that is not an image fails the build")
  func unreadable() throws {
    let fixtures = try ImportFixtures.directory()
    let text = try ImportFixtures.file("notes.txt", in: fixtures)

    #expect(throws: ImportPDFBuilder.BuildError.self) {
      try ImportPDFBuilder.build(images: [text], to: fixtures.appendingPathComponent("o.pdf"))
    }
  }
}
