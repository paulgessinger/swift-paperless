import DataModel
import Foundation
import GRDB
import os

/// What evaluating a filter over the cached documents gave.
public enum LocalQueryResult: Sendable, Equatable {
  case answered(LocalDocuments)
  /// The filter can't be evaluated on the device, for these reasons; nothing
  /// was evaluated.
  case unsupported(Set<LocalQueryUnsupportedReason>)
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
  /// The first `limit` documents matching `filter` in its sort order and the
  /// number of all matches, live: evaluated again whenever a table the filter
  /// reads changes. Nothing is stored.
  public func observeLocalDocuments(
    matching filter: FilterState, searchApi: FilterState.SearchApi, serverID: UUID, limit: Int
  ) -> AsyncThrowingStream<LocalQueryResult, Error> {
    // The closure is the query itself: GRDB records the tables it reads and
    // runs it again after a write to one of them.
    let observation =
      ValueObservation
      .tracking { [self] db -> LocalQueryResult in
        let plan = try localQueryPlan(
          db, filter: filter, searchApi: searchApi, serverID: serverID)
        // The plan has no condition for a filter it can't translate, so
        // running it would match too much.
        guard plan.isSupported else { return .unsupported(plan.unsupported) }
        let documents = try Self.documents(
          db, from: DocumentRecord.fetchAll(db, plan.rows(limit: limit)))
        let total = try plan.count.fetchOne(db) ?? documents.count
        return .answered(LocalDocuments(documents: documents, totalCount: total))
      }
      .removeDuplicates()
    return stream(observation)
  }

  /// The plan for `filter` with its text search resolved. `LocalQueryPlan`
  /// translates everything it can without the database; this adds what needs
  /// a read.
  private func localQueryPlan(
    _ db: GRDB.Database, filter: FilterState, searchApi: FilterState.SearchApi, serverID: UUID
  ) throws -> LocalQueryPlan {
    // Custom field conditions depend on the field's type and, for a select
    // field, on its option ids.
    let fields = try CustomFieldRecord.filter(Column("server_id") == serverID).fetchAll(db)
    var plan = LocalQueryPlan(
      filter: filter, searchApi: searchApi, serverID: serverID,
      customFields: Dictionary(
        fields.map { ($0.id, $0.payload.dataType) }, uniquingKeysWith: { first, _ in first }),
      selectOptions: Dictionary(
        fields.map { ($0.id, Set($0.payload.selectOptions.map(\.id))) },
        uniquingKeysWith: { first, _ in first }))
    // The plan has parsed the search text into needles but has no condition
    // for it yet.
    guard let search = plan.textSearch else { return plan }
    // A document without an indexed text can't be found by its text, so the
    // result would silently lack it.
    if search.inContent, try !Self.allTextsIndexed(db, serverID: serverID) {
      plan.markUnsupported(.textSearch)
    }
    // Skip the index lookups for a query that won't run.
    guard plan.isSupported else { return plan }
    // Titles are matched in SQL. For the texts, the documents containing each
    // needle are looked up in the index here, in this same read, and passed
    // in as id sets that the plan's SQL then tests `d.id` against.
    plan.addSearchConditions(
      contentMatches: search.inContent
        ? try Self.documents(db, containing: search.needles, serverID: serverID) : nil)
    return plan
  }

  /// The documents whose indexed text has each of `needles`, one set per
  /// needle. In a search of several needles one of digits only counts at a
  /// term's start or after ASCII punctuation (see
  /// ``Database/documents(matchingText:serverID:)``).
  private static func documents(
    _ db: GRDB.Database, containing needles: [String], serverID: UUID
  ) throws -> [Set<UInt>] {
    try needles.map { needle in
      let rows = try textIndexRows(
        db, containing: needle, bounded: needles.count > 1 && isDecimal(needle))
      // The row ids go in as one bound JSON array of integers, read back by
      // `json_each`: a list would run into SQLite's limit on bound values.
      //
      // One index probe per document, then the list is checked. The `+` keeps
      // SQLite from using the list in the probe, which would search the index
      // once per document and listed id.
      return Set(
        try UInt.fetchAll(
          db,
          sql: """
            SELECT d.id FROM document d
            CROSS JOIN text_index ti
              ON ti.server_id = d.server_id
              AND ti.version_id = COALESCE(NULLIF(d.current_version_id, 0), d.id)
            WHERE d.server_id = ?
              AND +ti.id IN (SELECT value FROM json_each(?))
            """,
          arguments: [serverID, "[" + rows.map(String.init).joined(separator: ",") + "]"]))
    }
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
