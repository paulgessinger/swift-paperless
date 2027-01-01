import CoreGraphics
import Foundation
import ImageIO
import Persistence
import Testing
import UniformTypeIdentifiers

@testable import AppShared

@Suite("Smaller images")
struct ImportReductionTests {
  private func drafts(
    _ sources: [URL], combined: Bool = false, origin: PendingImportRecord.Origin = .app,
    reduced: Bool = true, in harness: EngineHarness
  ) async throws -> [PendingImport] {
    let sources = sources.map { ImportSource(url: $0) }
    let drafts = try await harness.store.createDrafts(
      documents: combined ? [sources] : sources.map { [$0] }, serverID: harness.server,
      origin: origin, metadata: PendingImportMetadata(reducesImages: reduced))
    return drafts
  }

  private func properties(of url: URL) throws -> [CFString: Any] {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
  }

  private func reducedURL(
    of url: URL, in harness: EngineHarness
  ) async throws -> (url: URL, draft: PendingImport) {
    let draft = try await drafts([url], in: harness)[0]
    try harness.store.files.prepareReducedImages(of: draft)
    return (harness.store.files.uploadURL(for: draft.files[0], of: draft), draft)
  }

  @Test("A large image is scaled down as a JPEG that keeps its orientation")
  func scales() async throws {
    let harness = try EngineHarness()
    let image = try ImportFixtures.image(
      "a.png", type: .png, width: 4000, height: 1000, orientation: .right,
      in: harness.imports.fixtures)

    let (url, draft) = try await reducedURL(of: image, in: harness)

    let properties = try properties(of: url)
    #expect(url.pathExtension == "jpg")
    #expect(properties[kCGImagePropertyPixelWidth] as? Int == 3508)
    #expect(properties[kCGImagePropertyPixelHeight] as? Int == 877)
    #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
    #expect(harness.store.files.uploadSize(of: draft) < draft.byteSize)
  }

  @Test("A small image is compressed, not scaled up")
  func keepsPixels() async throws {
    let harness = try EngineHarness()
    let image = try ImportFixtures.image("a.jpg", type: .jpeg, in: harness.imports.fixtures)

    let (url, _) = try await reducedURL(of: image, in: harness)

    #expect(try properties(of: url)[kCGImagePropertyPixelWidth] as? Int == 320)
    let size = try ImportReduction.size(of: image)
    #expect(try ImportReduction.size(of: url) < size)
  }

  @Test("A transparent image gets a white background")
  func transparent() async throws {
    let harness = try EngineHarness()
    let context = try #require(
      CGContext(
        data: nil, width: 3600, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = harness.imports.fixtures.appendingPathComponent("a.tiff")
    let destination = try #require(
      CGImageDestinationCreateWithURL(image as CFURL, UTType.tiff.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    try #require(CGImageDestinationFinalize(destination))

    let (url, _) = try await reducedURL(of: image, in: harness)

    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let result = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(result.width == 3508)
    let pixels = try #require(result.dataProvider?.data as Data?)
    #expect(pixels[0] > 250)
  }

  @Test("An image is uploaded as it is if it has several pages, is unreadable or gets no smaller")
  func leftAlone() async throws {
    let harness = try EngineHarness()
    let fixtures = harness.imports.fixtures
    let page = try ImportFixtures.image("page.png", type: .png, in: fixtures)
    let source = try #require(CGImageSourceCreateWithURL(page as CFURL, nil))
    let pages = fixtures.appendingPathComponent("pages.tiff")
    let destination = try #require(
      CGImageDestinationCreateWithURL(pages as CFURL, UTType.tiff.identifier as CFString, 2, nil))
    for _ in 0..<2 { CGImageDestinationAddImageFromSource(destination, source, 0, nil) }
    try #require(CGImageDestinationFinalize(destination))
    let broken = try ImportFixtures.file("broken.png", in: fixtures)
    let small = fixtures.appendingPathComponent("small.jpg")
    try ImportJPEG.write(imageAt: page, to: small, quality: 0.1)

    for image in [pages, broken, small] {
      let (url, draft) = try await reducedURL(of: image, in: harness)
      let original = try Data(contentsOf: image)
      #expect(try Data(contentsOf: url) == original)
      #expect(url.pathExtension == image.pathExtension)
      #expect(harness.store.files.uploadSize(of: draft) == draft.byteSize)
    }
  }

  @Test("The smaller copy is uploaded under a name that fits it, and other files as they are")
  func uploads() async throws {
    let harness = try EngineHarness()
    let fixtures = harness.imports.fixtures
    let drafts = try await drafts(
      [
        try ImportFixtures.image("a.png", type: .png, in: fixtures),
        try ImportFixtures.image("b.jpeg", type: .jpeg, in: fixtures),
        try ImportFixtures.pdf("c.pdf", pages: 1, in: fixtures),
      ], in: harness)
    try await harness.store.enqueue(drafts.map(\.id), of: harness.server)

    await harness.run()

    let uploads = harness.transport.uploads
    #expect(uploads.map(\.filename) == ["a.jpg", "b.jpeg", "c.pdf"])
    #expect(uploads[0].bytes < Int(drafts[0].byteSize))
    #expect(uploads[1].bytes < Int(drafts[1].byteSize))
    #expect(uploads[2].bytes == Int(drafts[2].byteSize))
  }

  @Test("A combined PDF is made of the smaller copies, and of the images once that is undone")
  func combined() async throws {
    let harness = try EngineHarness()
    let fixtures = harness.imports.fixtures
    let images = try ["a.jpg", "b.jpg"].map {
      try ImportFixtures.image($0, type: .jpeg, in: fixtures)
    }
    var draft = try await drafts(images, combined: true, in: harness)[0]
    let files = harness.store.files

    let small = try files.preparePayload(for: draft)
    draft.record = try await harness.store.setReducesImages(
      false, drafts: [draft.id], of: harness.server)[0]
    let full = try files.preparePayload(for: draft)

    #expect(CGPDFDocument(small as CFURL)?.numberOfPages == 2)
    #expect(CGPDFDocument(full as CFURL)?.numberOfPages == 2)
    #expect(try ImportReduction.size(of: small) < draft.byteSize)
    #expect(try ImportReduction.size(of: full) > draft.byteSize)
  }

  @Test("An upload that arrived is recognized after the size was changed")
  func arrivedInOtherSize() async throws {
    let harness = try EngineHarness()
    let image = try ImportFixtures.image("a.jpg", type: .jpeg, in: harness.imports.fixtures)
    let draft = try await drafts([image], in: harness)[0]
    let sent = try harness.store.files.preparePayload(for: draft)
    let checksum = try ImportChecksum.candidates(of: sent)[0]
    try await harness.store.enqueue([draft.id], of: harness.server)
    harness.transport.script(.fail(StubImportTransport.lost, sent: 1))
    await harness.run()
    try await harness.store.edit(draft.id)
    try await harness.store.setReducesImages(false, drafts: [draft.id], of: harness.server)
    try await harness.store.enqueue([draft.id], of: harness.server)
    harness.transport.state.withLock { $0.documents = [checksum: 7] }

    await harness.run()

    #expect(harness.transport.uploads.count == 1)
    #expect(try await harness.record(draft.id).documentId == 7)
  }

  @Test("A document the server has in the other size is not taken for a lost upload")
  func otherSizeOnServer() async throws {
    let harness = try EngineHarness()
    let image = try ImportFixtures.image("a.jpg", type: .jpeg, in: harness.imports.fixtures)
    let draft = try await drafts([image], in: harness)[0]
    let original = try ImportChecksum.candidates(of: image)[0]
    harness.transport.state.withLock { $0.documents = [original: 7] }
    try await harness.store.enqueue([draft.id], of: harness.server)
    harness.transport.script(.fail(StubImportTransport.lost, sent: 1))
    await harness.run()
    try await harness.store.retry(draft.id)

    await harness.run()

    #expect(harness.transport.uploads.count == 2)
    #expect(try await harness.record(draft.id).state == .accepted)
  }

  @Test("Drafts of different sizes are combined in the original one and keep theirs when split")
  func combineMixed() async throws {
    let harness = try EngineHarness()
    let fixtures = harness.imports.fixtures
    let images = try ["a.jpg", "b.jpg"].map {
      try ImportFixtures.image($0, type: .jpeg, in: fixtures)
    }
    var parts = try await drafts(images, reduced: false, in: harness)
    parts[0].record = try await harness.store.setReducesImages(
      true, drafts: [parts[0].id], of: harness.server)[0]

    let pdf = try await harness.store.combine(parts.map(\.id))
    #expect(!pdf.isReduced)
    let split = try await harness.store.split(
      pdf.id, restoring: ImportCombination(of: parts, as: pdf))

    #expect(split.map(\.isReduced) == [true, false])
  }

  @Test("Splitting keeps the smaller copies and the choice made while combined")
  func split() async throws {
    let harness = try EngineHarness()
    let fixtures = harness.imports.fixtures
    let images = try ["a.jpg", "b.jpg"].map {
      try ImportFixtures.image($0, type: .jpeg, in: fixtures)
    }
    let parts = try await drafts(images, reduced: false, in: harness)
    let pdf = try await harness.store.combine(parts.map(\.id))
    let combination = ImportCombination(of: parts, as: pdf)
    try harness.store.files.prepareReducedImages(of: pdf)
    try await harness.store.setReducesImages(true, drafts: [pdf.id], of: harness.server)

    let split = try await harness.store.split(pdf.id, restoring: combination)

    #expect(split.map(\.isReduced) == [true, true])
    for draft in split {
      #expect(harness.store.files.reducedURL(for: draft.files[0]) != nil)
    }
  }

  @Test("A scan of one page is uploaded as a PDF, and scans are not combined with others")
  func scan() async throws {
    let harness = try EngineHarness()
    let fixtures = harness.imports.fixtures
    let page = try ImportFixtures.image("Scan.jpg", type: .jpeg, in: fixtures)
    let scans = try await drafts([page, page], origin: .scanner, reduced: false, in: harness)
    #expect(!ImportStore.canCombine(scans))
    try await harness.store.enqueue([scans[0].id], of: harness.server)

    await harness.run()

    #expect(harness.transport.uploads.map(\.filename) == ["Scan.pdf"])
  }
}
