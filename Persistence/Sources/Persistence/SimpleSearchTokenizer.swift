import Foundation
import GRDB
import SQLite3

/// The FTS5 tokenizer `swp_simple`: ``SimpleSearchAnalyzer`` for the texts
/// indexed, and a plain whitespace split for queries.
///
/// Queries name index terms as they are stored (taken from `text_fts_vocab`
/// or built with ``SimpleSearchAnalyzer``), so they are not analyzed again:
/// folding can leave uppercase in a term (`ᴀ` becomes `A`), which a second
/// lowercase pass would no longer match.
///
/// Every connection registers it (`Database`): SQLite needs it to open
/// `text_fts` at all, a delete through the trigger included.
final class SimpleSearchTokenizer: FTS5CustomTokenizer {
  static let name = "swp_simple"

  init(db: GRDB.Database, arguments: [String]) throws {}

  func tokenize(
    context: UnsafeMutableRawPointer?, tokenization: FTS5Tokenization,
    pText: UnsafePointer<CChar>?, nText: CInt, tokenCallback: @escaping FTS5TokenCallback
  ) -> CInt {
    guard let pText, nText > 0 else { return SQLITE_OK }
    let text = pText.withMemoryRebound(to: UInt8.self, capacity: Int(nText)) {
      String(decoding: UnsafeBufferPointer(start: $0, count: Int(nText)), as: UTF8.self)
    }
    var result = SQLITE_OK
    func emit(_ term: String, _ range: Range<Int>) {
      guard result == SQLITE_OK else { return }
      var term = term
      result = term.withUTF8 { bytes in
        bytes.withMemoryRebound(to: CChar.self) {
          tokenCallback(
            context, 0, $0.baseAddress, CInt($0.count), CInt(range.lowerBound),
            CInt(range.upperBound))
        }
      }
    }
    if tokenization.contains(.query) {
      // Offsets only serve highlighting, which a query has no use for.
      for term in text.unicodeScalars.split(whereSeparator: \.properties.isWhitespace) {
        emit(String(String.UnicodeScalarView(term)), 0..<0)
      }
    } else {
      SimpleSearchAnalyzer.forEachTerm(text, emit)
    }
    return result
  }
}
