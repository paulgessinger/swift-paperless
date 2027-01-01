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

  static func tiff(_ name: String, pages: Int, in directory: URL) throws -> URL {
    let page = try image("\(UUID().uuidString).jpg", type: .jpeg, in: directory)
    let source = try #require(CGImageSourceCreateWithURL(page as CFURL, nil))
    let url = directory.appendingPathComponent(name)
    let destination = try #require(
      CGImageDestinationCreateWithURL(
        url as CFURL, UTType.tiff.identifier as CFString, pages, nil))
    for _ in 0..<pages { CGImageDestinationAddImageFromSource(destination, source, 0, nil) }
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
    // Another process is about to give this one its name.
    let staged = store.root.appendingPathComponent(
      ImportFileStore.stagingPrefix + UUID().uuidString)
    try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)

    #expect(await store.removeOrphans(keeping: { [kept] }) == [orphan])
    #expect(FileManager.default.fileExists(atPath: store.directory(for: kept).path))
    #expect(FileManager.default.fileExists(atPath: store.directory(for: incoming).path))
    #expect(FileManager.default.fileExists(atPath: staged.path))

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

  /// The color in the middle of each quarter of a page: top left, top right,
  /// bottom left, bottom right, as "r", "g", "b" or "w". Loose enough for
  /// CMYK, whose green is a dull one in RGB.
  private func quarters(of pdf: URL) throws -> String {
    let page = try #require(CGPDFDocument(pdf as CFURL)?.page(at: 1))
    let box = page.getBoxRect(.mediaBox)
    let (width, height) = (Int(box.width), Int(box.height))
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let context = try #require(
      CGContext(
        data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.drawPDFPage(page)
    return [(1, 1), (3, 1), (1, 3), (3, 3)].map { x, y in
      let start = (y * height / 4 * width + x * width / 4) * 4
      let color = pixels[start..<start + 3]
      let bright = color.map { $0 > 200 || $0 >= 100 && $0 == color.max() }
      return switch bright {
      case [true, false, false]: "r"
      case [false, true, false]: "g"
      case [false, false, true]: "b"
      case [true, true, true]: "w"
      default: "?"
      }
    }.joined()
  }

  /// Red and green over blue and nothing, which JPEG shows as white.
  private func quartered(
    _ name: String, type: UTType, orientation: CGImagePropertyOrientation = .up,
    colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB(), in directory: URL
  ) throws -> URL {
    let isCMYK = colorSpace.model == .cmyk
    let context = try #require(
      CGContext(
        data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
        bitmapInfo: (isCMYK ? CGImageAlphaInfo.none : .premultipliedLast).rawValue))
    for (color, x, y) in [
      (CGColor(red: 1, green: 0, blue: 0, alpha: 1), 0, 20),
      (CGColor(red: 0, green: 1, blue: 0, alpha: 1), 40, 20),
      (CGColor(red: 0, green: 0, blue: 1, alpha: 1), 0, 0),
    ] {
      context.setFillColor(color)
      context.fill(CGRect(x: x, y: y, width: 40, height: 20))
    }
    let url = directory.appendingPathComponent(name)
    let destination = try #require(
      CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(
      destination, try #require(context.makeImage()),
      [
        kCGImagePropertyOrientation: orientation.rawValue,
        kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1),
      ] as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return url
  }

  @Test(
    "Pages show the image upright",
    arguments: [
      (CGImagePropertyOrientation.up, "rgbw"), (.upMirrored, "grwb"), (.down, "wbgr"),
      (.downMirrored, "bwrg"), (.leftMirrored, "rbgw"), (.right, "brwg"),
      (.rightMirrored, "wgbr"), (.left, "gwrb"),
    ])
  func orientation(_ orientation: CGImagePropertyOrientation, expected: String) throws {
    let fixtures = try ImportFixtures.directory()
    let output = fixtures.appendingPathComponent("out.pdf")
    for type in [UTType.jpeg, .heic] {
      let image = try quartered(
        "image", type: type, orientation: orientation, in: fixtures)
      try ImportPDFBuilder.build(images: [image], to: output)
      let shown = try quarters(of: output)
      #expect(shown == expected, "\(type)")
    }
  }

  @Test("Transparency turns white, and CMYK keeps its colors")
  func conversions() throws {
    let fixtures = try ImportFixtures.directory()
    let output = fixtures.appendingPathComponent("out.pdf")
    let png = try quartered("alpha.png", type: .png, in: fixtures)
    try ImportPDFBuilder.build(images: [png], to: output)
    #expect(try quarters(of: output) == "rgbw")

    let cmyk = try quartered(
      "cmyk.jpg", type: .jpeg, colorSpace: CGColorSpaceCreateDeviceCMYK(), in: fixtures)
    try ImportPDFBuilder.build(images: [cmyk], to: output)
    #expect(try quarters(of: output) == "rgbw")
  }

  @Test("The image's color profile goes into the PDF")
  func colorProfile() throws {
    let fixtures = try ImportFixtures.directory()
    let output = fixtures.appendingPathComponent("out.pdf")
    let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let image = try quartered("p3.jpg", type: .jpeg, colorSpace: space, in: fixtures)

    try ImportPDFBuilder.build(images: [image], to: output)

    let profile = try #require(space.copyICCData() as Data?)
    #expect(try Data(contentsOf: output).range(of: profile) != nil)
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

@Suite("ImportMemory")
struct ImportMemoryTests {
  private func image(
    _ name: String, type: UTType, isOpaque: Bool = true, interlaced: Bool = false, in directory: URL
  ) throws -> URL {
    let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
    let context = try #require(
      CGContext(
        data: nil, width: 2000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue))
    let url = directory.appendingPathComponent(name)
    let destination = try #require(
      CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(
      destination, try #require(context.makeImage()),
      interlaced
        ? [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 1]] as CFDictionary
        : nil)
    try #require(CGImageDestinationFinalize(destination))
    return url
  }

  @Test("The need depends on the pixels only where the whole image is decoded")
  func needs() throws {
    let directory = try ImportFixtures.directory()
    let base = 40_000_000
    let pixels = 2_000_000
    let jpeg = try image("a.jpg", type: .jpeg, in: directory)
    let heic = try image("a.heic", type: .heic, in: directory)
    let png = try image("a.png", type: .png, in: directory)
    let transparent = try image("b.png", type: .png, isOpaque: false, in: directory)
    let interlaced = try image("c.png", type: .png, interlaced: true, in: directory)
    let gif = try image("a.gif", type: .gif, in: directory)

    for url in [jpeg, heic, png, transparent] {
      #expect(ImportMemory.need(for: .preview, on: url) == base)
    }
    for url in [interlaced, gif] {
      #expect(ImportMemory.need(for: .preview, on: url) == base + 8 * pixels)
    }
    #expect(ImportMemory.need(for: .combining, on: jpeg) == base)
    #expect(ImportMemory.need(for: .combining, on: heic) == base + pixels)
    #expect(ImportMemory.need(for: .combining, on: png) == base + 4 * pixels)
    #expect(ImportMemory.need(for: .combining, on: transparent) == base + 12 * pixels)
  }

  @Test("One file that does not fit is enough to refuse")
  func allows() throws {
    let directory = try ImportFixtures.directory()
    let jpeg = try image("a.jpg", type: .jpeg, in: directory)
    let gif = try image("a.gif", type: .gif, in: directory)
    let available = ImportMemory.need(for: .preview, on: jpeg) + ImportMemory.reserve

    #expect(ImportMemory.allows(.preview, on: [jpeg], available: available))
    #expect(!ImportMemory.allows(.preview, on: [jpeg], available: available - 1))
    #expect(!ImportMemory.allows(.preview, on: [jpeg, gif], available: available))
    #expect(ImportMemory.allows(.preview, on: [jpeg, gif], available: nil))
  }
}
