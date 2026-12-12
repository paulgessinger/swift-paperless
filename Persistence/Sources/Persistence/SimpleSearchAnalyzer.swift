import Foundation
import GRDB

/// The terms Paperless-ngx 3.x indexes a text under for its simple searches
/// (`simple_title`, `simple_content`): NFC, split on Unicode whitespace, terms
/// of 129 UTF-8 bytes or more dropped, then each character lowercased and
/// ASCII-folded as tantivy does it (`_simple_search_analyzer` in the server's
/// `documents/search/_tokenizer.py`).
///
/// The full-text index tokenizes stored texts with it, and query terms are
/// built with it, so a term matches on the device exactly when it does on the
/// server. `scripts/generate_search_analyzer.py` produces the folding table
/// and the test vectors from tantivy itself.
public enum SimpleSearchAnalyzer {
  /// tantivy's `remove_long` limit: a term this long or longer is dropped,
  /// measured in UTF-8 bytes before lowercasing.
  static let lengthLimit = 129

  /// The terms of `text`, in order.
  public static func terms(_ text: String) -> [String] {
    var terms: [String] = []
    forEachTerm(text) { term, _ in terms.append(term) }
    return terms
  }

  /// Calls `body` with each term of `text` and the UTF-8 byte range of its
  /// source in the NFC form of `text`.
  static func forEachTerm(_ text: String, _ body: (String, Range<Int>) -> Void) {
    var normalized = text.precomposedStringWithCanonicalMapping
    normalized.withUTF8 { bytes in
      var start = 0
      var term: [UInt8] = []
      var index = 0
      func flush() {
        if !term.isEmpty, index - start < lengthLimit {
          body(String(decoding: term, as: UTF8.self), start..<index)
        }
        term.removeAll(keepingCapacity: true)
      }
      while index < bytes.count {
        let byte = bytes[index]
        // Most of a text is ASCII: no scalar to decode, nothing to fold.
        if byte < 0x80 {
          if byte == 0x20 || (0x09...0x0D).contains(byte) {
            flush()
            start = index + 1
          } else {
            term.append((0x41...0x5A).contains(byte) ? byte + 0x20 : byte)
          }
          index += 1
          continue
        }
        let width = UTF8.width(startingWith: byte)
        let scalar = Unicode.Scalar(decoding: bytes[index..<index + width])
        if scalar.properties.isWhitespace {
          flush()
          start = index + width
        } else {
          append(scalar, to: &term)
        }
        index += width
      }
      flush()
    }
  }

  /// A non-ASCII character of a term: lowercased, then each of the result
  /// folded.
  private static func append(_ scalar: Unicode.Scalar, to term: inout [UInt8]) {
    for lower in scalar.properties.lowercaseMapping.unicodeScalars {
      if let folded = asciiFolding(lower.value) {
        term.append(contentsOf: folded.utf8)
      } else {
        term.append(contentsOf: String(lower).utf8)
      }
    }
  }
}

extension UTF8 {
  /// The length of the sequence a valid lead byte starts.
  fileprivate static func width(startingWith byte: UInt8) -> Int {
    byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
  }
}

extension Unicode.Scalar {
  /// The scalar of one valid UTF-8 sequence.
  fileprivate init(decoding bytes: Slice<UnsafeBufferPointer<UInt8>>) {
    var iterator = bytes.makeIterator()
    var decoder = UTF8()
    guard case .scalarValue(let scalar) = decoder.decode(&iterator) else {
      self = "\u{FFFD}"
      return
    }
    self = scalar
  }
}

extension SimpleSearchAnalyzer {
  /// `swp_term_match(text, needle, bounded)`: whether a term of `text`
  /// contains `needle`, itself a term; with `bounded`, only at the term's
  /// start or after ASCII punctuation. The local document query searches
  /// titles with it, which have no index.
  ///
  /// Registered on every connection, and used in queries only: nothing in the
  /// schema refers to it.
  static let termMatch = DatabaseFunction("swp_term_match", argumentCount: 3, pure: true) {
    values in
    guard let text = String.fromDatabaseValue(values[0]),
      let needle = String.fromDatabaseValue(values[1])
    else { return false }
    let bounded = Bool.fromDatabaseValue(values[2]) ?? false
    var found = false
    forEachTerm(text) { term, _ in
      guard !found else { return }
      found =
        bounded
        ? Database.hasBoundedMatch(of: needle, in: term)
        : term.range(of: needle, options: .literal) != nil
    }
    return found
  }
}
