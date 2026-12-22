import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Combines images into one PDF, a page per image at the image's pixel size.
///
/// The PDF is written here rather than by Quartz, which decodes every image
/// it draws: a 48 MP photo takes about 200 MB, close to all a share extension
/// gets. A JPEG's data is copied from file to file as it is. Every other
/// format is converted to JPEG first, one image at a time.
public enum ImportPDFBuilder {
  public enum BuildError: Error {
    case unreadableImage(URL)
    case cannotCreate(URL)
  }

  /// Quality of the conversion to JPEG.
  static let conversionQuality = 0.9

  public static func build(images: [URL], to output: URL) throws {
    guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
      throw BuildError.cannotCreate(output)
    }
    var pdf = PDFFile(handle: try FileHandle(forWritingTo: output))
    defer { try? pdf.handle.close() }
    for url in images {
      try autoreleasepool {
        let converted = output.appendingPathExtension("jpg")
        defer { try? FileManager.default.removeItem(at: converted) }
        try pdf.addPage(try jpeg(of: url, converted: converted))
      }
    }
    try pdf.finish()
  }

  /// A JPEG file and what its PDF page has to say about it.
  fileprivate struct JPEG {
    var url: URL
    var size: CGSize
    var isGray: Bool
    var profile: Data?
    var orientation: CGImagePropertyOrientation
  }

  /// `url` itself if a PDF can hold its data, or else the image converted to
  /// JPEG at `converted`.
  private static func jpeg(of url: URL, converted: URL) throws -> JPEG {
    let (source, properties) = try open(url)
    let orientation =
      (properties[kCGImagePropertyOrientation] as? UInt32)
      .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
    if CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
      let jpeg = describe(source, properties, url: url, orientation: orientation)
    {
      return jpeg
    }

    guard
      let destination = CGImageDestinationCreateWithURL(
        converted as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw BuildError.cannotCreate(converted) }
    let options = [kCGImageDestinationLossyCompressionQuality: conversionQuality] as CFDictionary
    if isOpaqueRGBOrGray(properties) {
      CGImageDestinationAddImageFromSource(destination, source, 0, options)
    } else {
      // Drawn in RGB on white, which decodes the image.
      guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
        let flat = flattened(image)
      else { throw BuildError.unreadableImage(url) }
      CGImageDestinationAddImage(destination, flat, options)
    }
    guard CGImageDestinationFinalize(destination) else { throw BuildError.unreadableImage(url) }

    let (result, resultProperties) = try open(converted)
    guard
      let jpeg = describe(result, resultProperties, url: converted, orientation: orientation)
    else { throw BuildError.unreadableImage(url) }
    return jpeg
  }

  private static func flattened(_ image: CGImage) -> CGImage? {
    let space =
      image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
      ?? CGColorSpace(name: CGColorSpace.sRGB)
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    guard let space,
      let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(bounds)
    context.draw(image, in: bounds)
    return context.makeImage()
  }

  private static func open(_ url: URL) throws -> (CGImageSource, [CFString: Any]) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { throw BuildError.unreadableImage(url) }
    return (source, properties)
  }

  /// Whether an image can be converted without drawing it.
  static func isOpaqueRGBOrGray(_ properties: [CFString: Any]) -> Bool {
    isRGBOrGray(properties) && properties[kCGImagePropertyHasAlpha] as? Bool != true
  }

  private static func isRGBOrGray(_ properties: [CFString: Any]) -> Bool {
    let model = properties[kCGImagePropertyColorModel] as? String
    return model == kCGImagePropertyColorModelRGB as String
      || model == kCGImagePropertyColorModelGray as String
  }

  /// `nil` for a color model other than RGB and gray: CMYK is stored inverted
  /// by some writers and not by others.
  private static func describe(
    _ source: CGImageSource, _ properties: [CFString: Any], url: URL,
    orientation: CGImagePropertyOrientation
  ) -> JPEG? {
    guard isRGBOrGray(properties),
      // Creating the image does not decode it.
      let image = CGImageSourceCreateImageAtIndex(
        source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { return nil }
    return JPEG(
      url: url, size: CGSize(width: image.width, height: image.height),
      isGray: image.colorSpace?.model == .monochrome,
      profile: image.colorSpace?.copyICCData() as Data?, orientation: orientation)
  }
}

/// A PDF of one JPEG per page, written front to back.
private struct PDFFile {
  let handle: FileHandle
  private var position = 0
  /// Where each object starts, by its number from 1.
  private var offsets: [Int?] = [nil, nil]
  private var pages: [Int] = []

  /// Written last, when the pages are known, under numbers taken first.
  private static let catalog = 1
  private static let pageTree = 2

  init(handle: FileHandle) {
    self.handle = handle
  }

  private mutating func write(_ data: Data) throws {
    try handle.write(contentsOf: data)
    position += data.count
  }

  private mutating func write(_ text: String) throws {
    try write(Data(text.utf8))
  }

  private mutating func writeObject(
    _ dictionary: String, stream: Stream? = nil, number: Int? = nil
  ) throws -> Int {
    if position == 0 { try write("%PDF-1.4\n") }
    if number == nil { offsets.append(nil) }
    let number = number ?? offsets.count
    offsets[number - 1] = position
    try write("\(number) 0 obj\n")
    if let stream {
      try write("<< \(dictionary) /Length \(try stream.length) >>\nstream\n")
      switch stream {
      case .data(let data): try write(data)
      case .file(let url): try copy(url)
      }
      try write("\nendstream")
    } else {
      try write("<< \(dictionary) >>")
    }
    try write("\nendobj\n")
    return number
  }

  private enum Stream {
    case data(Data)
    case file(URL)

    var length: Int {
      get throws {
        switch self {
        case .data(let data): data.count
        case .file(let url):
          try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        }
      }
    }
  }

  private mutating func copy(_ url: URL) throws {
    let source = try FileHandle(forReadingFrom: url)
    defer { try? source.close() }
    var isDone = false
    while !isDone {
      try autoreleasepool {
        let chunk = try source.read(upToCount: 1 << 20) ?? Data()
        isDone = chunk.isEmpty
        try write(chunk)
      }
    }
  }

  mutating func addPage(_ jpeg: ImportPDFBuilder.JPEG) throws {
    let device = jpeg.isGray ? "/DeviceGray" : "/DeviceRGB"
    var colorSpace = device
    if let profile = jpeg.profile {
      let number = try writeObject(
        "/N \(jpeg.isGray ? 1 : 3) /Alternate \(device)", stream: .data(profile))
      colorSpace = "[/ICCBased \(number) 0 R]"
    }
    let (width, height) = (Int(jpeg.size.width), Int(jpeg.size.height))
    let image = try writeObject(
      "/Type /XObject /Subtype /Image /Width \(width) /Height \(height) "
        + "/ColorSpace \(colorSpace) /BitsPerComponent 8 /Filter /DCTDecode",
      stream: .file(jpeg.url))

    let t = jpeg.orientation.transform(for: jpeg.size)
    let box = CGRect(origin: .zero, size: jpeg.size).applying(t)
    let matrix = [t.a, t.b, t.c, t.d, t.tx, t.ty].map { String(Int($0)) }.joined(separator: " ")
    let content = try writeObject(
      "", stream: .data(Data("\(matrix) cm \(width) 0 0 \(height) 0 0 cm /Image Do".utf8)))
    pages.append(
      try writeObject(
        "/Type /Page /Parent \(Self.pageTree) 0 R "
          + "/MediaBox [0 0 \(Int(box.width)) \(Int(box.height))] "
          + "/Resources << /XObject << /Image \(image) 0 R >> >> /Contents \(content) 0 R"))
  }

  mutating func finish() throws {
    let kids = pages.map { "\($0) 0 R" }.joined(separator: " ")
    _ = try writeObject(
      "/Type /Pages /Count \(pages.count) /Kids [\(kids)]", number: Self.pageTree)
    _ = try writeObject("/Type /Catalog /Pages \(Self.pageTree) 0 R", number: Self.catalog)
    let table = position
    // Every entry is 20 bytes long, the line end included.
    let entries = offsets.map { String(format: "%010lld 00000 n \n", Int64($0 ?? 0)) }.joined()
    try write("xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n\(entries)")
    try write(
      "trailer\n<< /Size \(offsets.count + 1) /Root \(Self.catalog) 0 R >>\n"
        + "startxref\n\(table)\n%%EOF\n")
  }
}

extension CGImagePropertyOrientation {
  /// Maps the stored pixels, drawn in a `size` rectangle at the origin, to the
  /// upright image, again with its lower left corner at the origin.
  fileprivate func transform(for size: CGSize) -> CGAffineTransform {
    let (w, h) = (size.width, size.height)
    return switch self {
    case .up: .identity
    case .upMirrored: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
    case .down: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
    case .downMirrored: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
    // Stored rotated 90° counter-clockwise: turn clockwise to show upright.
    case .right: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
    case .left: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
    case .leftMirrored: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
    case .rightMirrored: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    }
  }
}
