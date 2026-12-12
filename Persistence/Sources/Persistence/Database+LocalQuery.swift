import DataModel
import Foundation
import GRDB
import os

/// What evaluating a filter over the cached rows gave.
public enum LocalQueryResult<Answer: Sendable>: Sendable {
  case answered(Answer)
  /// The filter has a rule with no local equivalent; nothing was evaluated.
  case unsupported(Set<LocalQueryLimit>)
}

extension LocalQueryResult: Equatable where Answer: Equatable {}

/// One document of a local answer, with what a later comparison against the
/// server's answer needs to explain a difference.
public struct LocalQueryMatch: Sendable, Equatable {
  public let id: UInt
  /// The cached row's `modified` when the answer was computed.
  public let modified: Date?

  public init(id: UInt, modified: Date?) {
    self.id = id
    self.modified = modified
  }
}

/// A filter's result from the cached rows, in the list's order.
public struct LocalQueryAnswer: Sendable, Equatable {
  public let matches: [LocalQueryMatch]
  /// The filters that were evaluated, names only.
  public let filters: [String]

  public init(matches: [LocalQueryMatch], filters: [String]) {
    self.matches = matches
    self.filters = filters
  }
}

/// The first documents of a filter's result from the cached rows, and how
/// many the result has in all.
public struct LocalDocuments: Sendable, Equatable {
  public let documents: [Document]
  public let totalCount: Int
}

/// Evaluating a document filter over the cached rows instead of asking the
/// server.
///
/// The result covers the rows as they are cached, and follows the server's
/// meaning of each filter without guaranteeing its result (see
/// ``LocalQueryPlan``).
extension Database {
  /// The documents matching `filter`, in order. With `skippingShortSearches`,
  /// a search term of one or two characters makes the filter unsupported.
  public func localDocuments(
    matching filter: FilterState, searchApi: FilterState.SearchApi, serverID: UUID,
    skippingShortSearches: Bool = false
  ) async throws -> LocalQueryResult<LocalQueryAnswer> {
    try await wrappingAsync("localDocuments(matching:)") {
      try await writer.read { db in
        let plan = try self.localQueryPlan(
          db, filter: filter, searchApi: searchApi, serverID: serverID,
          skippingShortSearches: skippingShortSearches)
        guard plan.limits.isEmpty else { return .unsupported(plan.limits) }
        let matches = try plan.rows().fetchAll(db).map { row in
          LocalQueryMatch(
            id: row["id"],
            // Read as the stored REAL: the column holds reference-date seconds.
            modified: (row["modified"] as Double?).map(Date.init(timeIntervalSinceReferenceDate:))
          )
        }
        return .answered(LocalQueryAnswer(matches: matches, filters: plan.filters))
      }
    }
  }

  /// The first `limit` documents matching `filter`, live: evaluated again
  /// whenever a table the filter reads changes. Nothing is stored.
  public func observeLocalDocuments(
    matching filter: FilterState, searchApi: FilterState.SearchApi, serverID: UUID, limit: Int
  ) -> AsyncThrowingStream<LocalQueryResult<LocalDocuments>, Error> {
    let observation =
      ValueObservation
      .tracking { [self] db -> LocalQueryResult<LocalDocuments> in
        let plan = try localQueryPlan(
          db, filter: filter, searchApi: searchApi, serverID: serverID)
        guard plan.limits.isEmpty else { return .unsupported(plan.limits) }
        let documents = try Self.documents(
          db, from: DocumentRecord.fetchAll(db, plan.rows(limit: limit)))
        let total = try plan.count.fetchOne(db) ?? documents.count
        return .answered(LocalDocuments(documents: documents, totalCount: total))
      }
      .removeDuplicates()
    return stream(observation)
  }

  /// The cached `modified` of each of `ids` that has a row.
  public func cachedDocumentModified(
    serverID: UUID, ids: [UInt]
  ) async throws -> [UInt: Date?] {
    guard !ids.isEmpty else { return [:] }
    return try await wrappingAsync("cachedDocumentModified") {
      try await writer.read { db in
        let rows = try Row.fetchAll(
          db,
          sql: """
            SELECT id, modified FROM document
            WHERE server_id = ? AND id IN (SELECT value FROM json_each(?))
            """,
          arguments: [serverID, "[" + ids.map(String.init).joined(separator: ",") + "]"])
        return Dictionary(
          rows.map { row in
            (
              row["id"] as UInt,
              (row["modified"] as Double?).map(Date.init(timeIntervalSinceReferenceDate:))
            )
          }, uniquingKeysWith: { first, _ in first })
      }
    }
  }

  /// The plan for `filter` with its text search resolved.
  private func localQueryPlan(
    _ db: GRDB.Database, filter: FilterState, searchApi: FilterState.SearchApi, serverID: UUID,
    skippingShortSearches: Bool = false
  ) throws -> LocalQueryPlan {
    let fields = try CustomFieldRecord.filter(Column("server_id") == serverID).fetchAll(db)
    var plan = LocalQueryPlan(
      filter: filter, searchApi: searchApi, serverID: serverID,
      customFields: Dictionary(
        fields.map { ($0.id, $0.payload.dataType) }, uniquingKeysWith: { first, _ in first }))
    guard let search = plan.textSearch else { return plan }
    if skippingShortSearches, search.isShort {
      plan.add(limit: .shortSearch)
    }
    if search.inContent, try !Self.allTextsIndexed(db, serverID: serverID) {
      plan.add(limit: .textSearch)
    }
    guard plan.limits.isEmpty else { return plan }
    plan.addSearch(
      inContent: search.inContent
        ? try textMatches.documents(db, containing: search.needles, serverID: serverID) : nil)
    return plan
  }

  /// Whether the index holds a text for the current version of each of the
  /// server's cached documents. A search of the texts would miss the
  /// documents without one.
  private static func allTextsIndexed(_ db: GRDB.Database, serverID: UUID) throws -> Bool {
    try Bool.fetchOne(
      db,
      sql: """
        SELECT NOT EXISTS (
          SELECT 1 FROM document d
          WHERE d.server_id = ?
            AND NOT EXISTS (
              SELECT 1 FROM text_index ti
              WHERE ti.server_id = d.server_id
                AND ti.version_id = COALESCE(NULLIF(d.current_version_id, 0), d.id)))
        """,
      arguments: [serverID]) ?? false
  }
}

/// The documents whose indexed text has a needle, kept from one lookup to the
/// next for as long as the text index is unchanged.
///
/// A live local query runs again whenever a document row changes, and the
/// lookup is the costly part of it: a scan of the index's vocabulary and one
/// index query per term found. The index changes far less often than the rows.
final class TextMatchCache: Sendable {
  private struct Key: Hashable {
    let serverID: UUID
    let needle: String
    let bounded: Bool
  }

  private struct State {
    /// `text_index`'s highest id and row count when `documents` was filled. An
    /// added, replaced or removed text changes one of the two.
    var fingerprint: [Int64] = []
    var documents: [Key: Set<UInt>] = [:]
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  /// The documents whose text has each of `needles`, one set per needle. In a
  /// search of several needles one of digits only counts at a term's start or
  /// after ASCII punctuation (see ``Database/documents(matchingText:serverID:)``).
  func documents(
    _ db: GRDB.Database, containing needles: [String], serverID: UUID
  ) throws -> [Set<UInt>] {
    let row = try Row.fetchOne(db, sql: "SELECT COALESCE(MAX(id), 0), COUNT(*) FROM text_index")
    let fingerprint: [Int64] = row.map { [$0[0], $0[1]] } ?? []
    return try needles.map { needle in
      let key = Key(
        serverID: serverID, needle: needle,
        bounded: needles.count > 1 && Database.isDecimal(needle))
      let cached = state.withLock { $0.fingerprint == fingerprint ? $0.documents[key] : nil }
      if let cached { return cached }

      let rows = try Database.textIndexRows(db, containing: needle, bounded: key.bounded)
      let documents = Set(
        try UInt.fetchAll(
          db,
          sql: """
            SELECT d.id FROM text_index ti
            JOIN document d
              ON d.server_id = ti.server_id
              AND COALESCE(NULLIF(d.current_version_id, 0), d.id) = ti.version_id
            WHERE ti.server_id = ?
              AND ti.id IN (SELECT value FROM json_each(?))
            """,
          arguments: [serverID, "[" + rows.map(String.init).joined(separator: ",") + "]"]))
      state.withLock {
        if $0.fingerprint != fingerprint {
          $0 = State(fingerprint: fingerprint)
        }
        // A few searches' worth: the one on screen and the ones typed on the
        // way to it.
        if $0.documents.count >= 32 { $0.documents.removeAll() }
        $0.documents[key] = documents
      }
      return documents
    }
  }
}
