import Common
import Foundation
import GRDB

/// A stored text the full-text index doesn't hold as stored.
public struct TextIndexCandidate: Sendable, Equatable {
  public let key: ContentStore.Key
  /// The `file` row's; the text is indexed only if the row still has it.
  public let storedAt: Double
  public let checksum: String?
  /// The `file` row's rowid, the tiebreak for paging.
  let fileRowID: Int64
}

/// A document found by its stored text.
public struct TextIndexMatch: Sendable, Equatable {
  public let documentID: UInt
  public let title: String
}

/// The full-text index over the stored texts (`text_index`, `text_fts`; see
/// `V23_CreateTextIndex`).
///
/// A text is indexed as it is stored (``recordFile(_:documentID:size:modified:checksum:storedAt:lastAccessedAt:text:)``),
/// and texts stored without being indexed are picked up by ``TextIndexer``.
/// Removal needs no caller: an entry goes with its `file` row.
///
/// Async only, like every cache table — see the rule in `Database+Connections`.
extension Database {
  /// Stored texts the index doesn't hold, or holds another version of, newest
  /// first, after `cursor` when given.
  public func textsAwaitingIndex(
    limit: Int, after cursor: TextIndexCandidate? = nil
  ) async throws -> [TextIndexCandidate] {
    try await wrappingAsync("textsAwaitingIndex") {
      try await writer.read { db in
        try Row.fetchAll(
          db,
          sql: """
            SELECT f.rowid, f.server_id, f.version_id, f.stored_at, f.checksum
            FROM file f \(Self.awaitingIndex)
              AND (?1 IS NULL OR (f.stored_at, f.rowid) < (?1, ?2))
            ORDER BY f.stored_at DESC, f.rowid DESC
            LIMIT ?3
            """,
          arguments: [cursor?.storedAt, cursor?.fileRowID, limit]
        ).map {
          TextIndexCandidate(
            key: ContentStore.Key(
              serverID: $0["server_id"], versionID: $0["version_id"], kind: .content),
            storedAt: $0["stored_at"], checksum: $0["checksum"], fileRowID: $0["rowid"])
        }
      }
    }
  }

  /// How many stored texts the index doesn't hold as stored.
  public func countTextsAwaitingIndex() async throws -> Int {
    try await wrappingAsync("countTextsAwaitingIndex") {
      try await writer.read { db in
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file f \(Self.awaitingIndex)") ?? 0
      }
    }
  }

  /// Index each text whose `file` row is still as its candidate read it; a
  /// changed row is left to the next pass. Returns how many were written.
  @discardableResult
  public func indexTexts(_ texts: [(candidate: TextIndexCandidate, text: String)]) async throws
    -> Int
  {
    guard !texts.isEmpty else { return 0 }
    return try await wrappingAsync("indexTexts") {
      try await writer.write { db in
        var written = 0
        for (candidate, text) in texts {
          let key = candidate.key
          let isCurrent =
            try Self.file(
              serverID: key.serverID, versionID: key.versionID, kind: key.kind.rawValue
            )
            .filter(
              Column("stored_at") == candidate.storedAt
                && Column("checksum") == candidate.checksum
            )
            .isEmpty(db) == false
          guard isCurrent else { continue }
          try Self.indexText(db, key, checksum: candidate.checksum, text: text)
          written += 1
        }
        return written
      }
    }
  }

  /// The server's documents whose stored text holds every word of `query`,
  /// each as a prefix. For checking the index, not for the document list.
  public func documents(matchingText query: String, serverID: UUID) async throws
    -> [TextIndexMatch]
  {
    let words = Self.textIndexTerms(query)
    guard !words.isEmpty else { return [] }
    let match = words.map { "\"\($0)\"*" }.joined(separator: " AND ")
    return try await wrappingAsync("documents(matchingText:)") {
      try await writer.read { db in
        try Row.fetchAll(
          db,
          sql: """
            SELECT d.id, d.title FROM text_index ti
            JOIN document d
              ON d.server_id = ti.server_id
              AND COALESCE(NULLIF(d.current_version_id, 0), d.id) = ti.version_id
            WHERE ti.server_id = ?
              AND ti.id IN (SELECT rowid FROM text_fts WHERE text_fts MATCH ?)
            ORDER BY d.id
            """,
          arguments: [serverID, match]
        ).map { TextIndexMatch(documentID: $0["id"], title: $0["title"]) }
      }
    }
  }

  /// Bytes the index's words take, every server's. Read from the index
  /// itself, so it drops when texts go even though the database file, which
  /// is never vacuumed, keeps its size.
  public func textIndexBytes() async throws -> Int64 {
    try await wrappingAsync("textIndexBytes") {
      try await writer.read { db in
        try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(LENGTH(block)), 0) FROM text_fts_data")
          ?? 0
      }
    }
  }

  /// Merge the index's segments, after indexing many texts.
  public func optimizeTextIndex() async throws {
    try await wrappingAsync("optimizeTextIndex") {
      try await writer.write { db in
        try db.execute(sql: "INSERT INTO text_fts (text_fts) VALUES ('optimize')")
      }
    }
  }

  // MARK: - Query bodies

  /// Index `text` as the text at `key`, replacing an entry with another
  /// checksum. The caller has written the `file` row.
  static func indexText(
    _ db: GRDB.Database, _ key: ContentStore.Key, checksum: String?, text: String
  ) throws {
    let entry = try Row.fetchOne(
      db, sql: "SELECT id, checksum FROM text_index WHERE server_id = ? AND version_id = ?",
      arguments: [key.serverID, key.versionID])
    if let entry {
      if let checksum, entry["checksum"] == checksum { return }
      // The trigger takes the words out with it.
      try db.execute(sql: "DELETE FROM text_index WHERE id = ?", arguments: [entry["id"] as Int64])
    }
    try db.execute(
      sql: "INSERT INTO text_index (server_id, version_id, checksum) VALUES (?, ?, ?)",
      arguments: [key.serverID, key.versionID, checksum])
    try db.execute(
      sql: "INSERT INTO text_fts (rowid, content) VALUES (?, ?)",
      arguments: [db.lastInsertedRowID, text])
  }

  /// Drop the entry at `key` unless it holds the text with `checksum`; the
  /// caller has written the row without its text.
  static func dropStaleText(
    _ db: GRDB.Database, _ key: ContentStore.Key, checksum: String?
  ) throws {
    try db.execute(
      sql: """
        DELETE FROM text_index
        WHERE server_id = ?1 AND version_id = ?2 AND (?3 IS NULL OR checksum IS NOT ?3)
        """,
      arguments: [key.serverID, key.versionID, checksum])
  }

  /// `query` split where the tokenizer splits, so each term is one token: a
  /// term of several would be a phrase, which `detail=none` rejects.
  /// unicode61 keeps letters, numbers and private-use characters; composing
  /// first keeps an accented letter whole.
  static func textIndexTerms(_ query: String) -> [String] {
    query.precomposedStringWithCanonicalMapping.unicodeScalars
      .split { scalar in
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
          .decimalNumber, .letterNumber, .otherNumber, .privateUse:
          false
        default: true
        }
      }
      .map { String(String.UnicodeScalarView($0)) }
  }

  /// `file f` narrowed to the texts the index doesn't hold as stored. An entry
  /// without a checksum stands for a row without one.
  private static let awaitingIndex = """
    LEFT JOIN text_index ti ON ti.server_id = f.server_id AND ti.version_id = f.version_id
    WHERE f.kind = 'content' AND (ti.id IS NULL OR ti.checksum IS NOT f.checksum)
    """
}
