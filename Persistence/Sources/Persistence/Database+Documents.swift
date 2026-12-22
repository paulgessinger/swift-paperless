import DataModel
import Foundation
import GRDB

/// Document-cache operations — the only entry points AppShared uses to read or
/// mutate document rows and cached query orderings; GRDB stays sealed inside
/// `Persistence`.
///
/// Reads are pure cache reads (no network — that's the caching repository's
/// `fillQuery`/`sync`). Writes are either a query fill (`replaceQueryPage` /
/// `appendQueryPage`, the network → DB replay materialization) or a single
/// pessimistic-mutation write-through (`upsertDocument`, `deleteDocuments`).
///
/// Async only, like every cache table — see the rule in `Database+Connections`.
/// The `static` bodies taking a `GRDB.Database` handle are what in-package
/// seeding and the multi-step transactions compose
/// from; nothing outside the package can reach the blocking form.
extension Database {
  // MARK: - Writes

  /// Upsert a batch of documents. Every stored row is the complete object (the
  /// list carries `full_perms`), so this is a straight replace — there is no
  /// projection level to preserve.
  ///
  /// With `deletions`, captured before the documents were requested, those
  /// deleted since are skipped, as in
  /// ``applyChangedDocuments(_:serverID:deletions:)``.
  public func upsertDocuments(
    _ domains: [Document], serverID: UUID, deletions: DocumentDeletionMark? = nil
  ) async throws {
    try await wrappingAsync("upsertDocuments") {
      try await writer.write { [deletionLog] db in
        var domains = domains
        if let deletions {
          let deleted = deletionLog.deleted(since: deletions, serverID: serverID)
          domains.removeAll { deleted.ids.contains($0.id) }
        }
        _ = try Self.writeDocumentRows(db, domains, serverID: serverID)
      }
    }
  }

  /// Upsert document rows (a straight replace: every write is the complete
  /// object), replace the cached notes of those that carry them, and mark stale
  /// every cached list that placed one of them under a different or unknown
  /// `modified`. Returns how many lists were newly marked.
  ///
  /// Every document write goes through here, so a list is marked whichever path
  /// brings the new copy in first. An unknown placement (a skeleton) is marked
  /// too: only a rewrite of that list can say where the document belongs.
  @discardableResult
  static func writeDocumentRows(
    _ db: GRDB.Database, _ domains: [Document], serverID: UUID
  ) throws -> Int {
    guard !domains.isEmpty else { return 0 }
    for domain in domains {
      try DocumentRecord(serverId: serverID, domain: domain).upsert(db)
      try writeTags(db, domain.tags, documentID: domain.id, serverID: serverID)
      try writeCustomFields(db, domain.customFields, documentID: domain.id, serverID: serverID)
    }
    if try canViewNotes(db, serverID: serverID) {
      for domain in domains {
        guard let notes = domain.notes.notes else { continue }
        try DocumentNoteRecord(serverId: serverID, documentId: domain.id, notes: notes).upsert(db)
      }
    }
    return try markMovedPlacements(db, ids: domains.map(\.id), serverID: serverID)
  }

  /// Replace a document's `document_tag` rows with `tags`, in their order.
  private static func writeTags(
    _ db: GRDB.Database, _ tags: [UInt], documentID: UInt, serverID: UUID
  ) throws {
    try db.execute(
      sql: "DELETE FROM document_tag WHERE server_id = ? AND document_id = ?",
      arguments: [serverID, documentID])
    let insert = try db.cachedStatement(
      sql: """
        INSERT OR IGNORE INTO document_tag (server_id, document_id, tag_id, position)
        VALUES (?, ?, ?, ?)
        """)
    for (position, tag) in tags.enumerated() {
      try insert.execute(arguments: [serverID, documentID, tag, position])
    }
  }

  /// Replace a document's `document_custom_field` rows with `entries`, in
  /// their order.
  private static func writeCustomFields(
    _ db: GRDB.Database, _ entries: CustomFieldRawEntryList, documentID: UInt, serverID: UUID
  ) throws {
    try db.execute(
      sql: "DELETE FROM document_custom_field WHERE server_id = ? AND document_id = ?",
      arguments: [serverID, documentID])
    let insert = try db.cachedStatement(
      sql: """
        INSERT INTO document_custom_field (server_id, document_id, position, field_id, value)
        VALUES (?, ?, ?, ?, ?)
        """)
    for (position, entry) in entries.enumerated() {
      // An unknown value can't be encoded, so it can't be sent back to the
      // server either. `{}` reads back as unknown, so the document reads back
      // as the server sent it.
      let value =
        entry.value == .unknown
        ? "{}" : String(decoding: try ElementStorage.encoder.encode(entry.value), as: UTF8.self)
      try insert.execute(arguments: [serverID, documentID, position, entry.field, value])
    }
  }

  /// The documents `records` stand for, each with its tags and custom field
  /// values, which two more queries read from their tables.
  static func documents(_ db: GRDB.Database, from records: [DocumentRecord]) throws -> [Document] {
    var tags: [UUID: [UInt: [UInt]]] = [:]
    var fields: [UUID: [UInt: [CustomFieldRawEntry]]] = [:]
    for (serverID, group) in Dictionary(grouping: records, by: \.serverId) {
      let ids = "[" + group.map { String($0.id) }.joined(separator: ",") + "]"
      let tagRows = try Row.fetchAll(
        db,
        sql: """
          SELECT document_id, tag_id FROM document_tag
          WHERE server_id = ? AND document_id IN (SELECT value FROM json_each(?))
          ORDER BY document_id, position
          """,
        arguments: [serverID, ids])
      for row in tagRows {
        tags[serverID, default: [:]][row["document_id"], default: []].append(row["tag_id"])
      }
      let fieldRows = try Row.fetchAll(
        db,
        sql: """
          SELECT document_id, field_id, value FROM document_custom_field
          WHERE server_id = ? AND document_id IN (SELECT value FROM json_each(?))
          ORDER BY document_id, position
          """,
        arguments: [serverID, ids])
      for row in fieldRows {
        let value = try ElementStorage.decoder.decode(
          CustomFieldRawValue.self, from: Data((row["value"] as String).utf8))
        fields[serverID, default: [:]][row["document_id"], default: []].append(
          CustomFieldRawEntry(field: row["field_id"], value: value))
      }
    }
    return records.map {
      $0.domain(
        tags: tags[$0.serverId]?[$0.id] ?? [],
        customFields: CustomFieldRawEntryList(fields[$0.serverId]?[$0.id] ?? []))
    }
  }

  /// The document `record` stands for, with its tags and custom field values.
  static func document(_ db: GRDB.Database, from record: DocumentRecord?) throws -> Document? {
    try record.flatMap { try documents(db, from: [$0]).first }
  }

  /// Whether the cached permissions let the user view notes; `true` while none
  /// are cached, like the detail fill. Document responses include notes
  /// regardless, but `/notes/` refuses them without this permission, and the
  /// cache holds only what that endpoint would return.
  private static func canViewNotes(_ db: GRDB.Database, serverID: UUID) throws -> Bool {
    try UISettingsRecord.fetchOne(db, key: serverID)?.domain.permissions
      .test(.view, for: .note) ?? true
  }

  /// The placement check for a batch of just-written rows: two statements
  /// however many rows, since per-row queries tripled the cost of a fill page.
  private static func markMovedPlacements(
    _ db: GRDB.Database, ids: [UInt], serverID: UUID
  ) throws -> Int {
    let idList = "[" + ids.map(String.init).joined(separator: ",") + "]"
    let newlyStale = try Bool.fetchAll(
      db.cachedStatement(
        sql: """
          UPDATE query_meta SET order_generation = order_generation + 1
          WHERE server_id = ?1 AND query_key IN (
            SELECT q.query_key FROM query_order q
            JOIN document d ON d.server_id = q.server_id AND d.id = q.remote_id
            WHERE q.server_id = ?1 AND q.remote_id IN (SELECT value FROM json_each(?2))
              AND d.modified IS NOT NULL AND q.placed_modified IS NOT d.modified)
          RETURNING order_generation = order_basis + 1
          """),
      arguments: [serverID, idList]
    ).filter { $0 }.count
    try db.cachedStatement(
      sql: """
        UPDATE query_order SET placed_modified = d.modified
        FROM document d
        WHERE query_order.server_id = ?1
          AND query_order.remote_id IN (SELECT value FROM json_each(?2))
          AND d.server_id = query_order.server_id AND d.id = query_order.remote_id
          AND d.modified IS NOT NULL AND query_order.placed_modified IS NOT d.modified
        """
    ).execute(arguments: [serverID, idList])
    return newlyStale
  }

  /// Apply a page of the changed-documents delta (R3δ): upsert the documents,
  /// replace or drop their cached notes, and mark stale the cached lists they
  /// may have moved in, in one transaction. Returns how many lists were newly
  /// marked.
  ///
  /// A note edit bumps `modified`, so any of these documents may have changed
  /// notes. Documents that carry their notes get them replaced; the rest (older
  /// servers send only note ids, or notes can't be viewed) lose their cached
  /// notes. One transaction so a note write-through can't land between the
  /// upsert and the drop and be deleted by it.
  ///
  /// Documents deleted after `deletions` are skipped. A deletion the bounded
  /// log has already evicted isn't seen; a row brought back that way is dropped
  /// by the next remote-delete reconcile, which diffs `document` rows.
  @discardableResult
  public func applyChangedDocuments(
    _ domains: [Document], serverID: UUID, deletions: DocumentDeletionMark
  ) async throws -> Int {
    guard !domains.isEmpty else { return 0 }
    return try await wrappingAsync("applyChangedDocuments") {
      try await writer.write { db in
        let deleted = deletionLog.deleted(since: deletions, serverID: serverID)
        let domains = domains.filter { !deleted.ids.contains($0.id) }
        let marked = try Self.writeDocumentRows(db, domains, serverID: serverID)
        let replaced = try Self.canViewNotes(db, serverID: serverID)
        let unlisted = domains.filter { !replaced || $0.notes.notes == nil }
        try Self.dropNotes(serverID: serverID, documentIDs: unlisted.map(\.id), db)
        return marked
      }
    }
  }

  /// Single-row write-through (pessimistic mutation).
  public func upsertDocument(_ domain: Document, serverID: UUID) async throws {
    try await wrappingAsync("upsertDocument") {
      try await writer.write { _ = try Self.writeDocumentRows($0, [domain], serverID: serverID) }
    }
  }

  /// Page 1 of a fill: replace a cached query's order with `documents` and
  /// upsert their rows, in one transaction.
  ///
  /// `basis` is captured before the page was requested. Documents deleted since
  /// are skipped as in
  /// ``appendQueryPage(queryKey:serverID:documents:startPosition:totalCount:deletions:)``.
  /// - Returns: `false`, writing nothing, if a rewrite with a newer basis has
  ///   already landed.
  @discardableResult
  public func replaceQueryPage(
    queryKey: QueryKey, serverID: UUID, documents: [Document], totalCount: UInt?,
    basis: QueryWriteBasis
  ) async throws -> Bool {
    try await wrappingAsync("replaceQueryPage") {
      try await writer.write { db in
        guard try Self.accepts(basis.generation, db, queryKey: queryKey, serverID: serverID)
        else {
          return false
        }
        let deleted = deletionLog.deleted(since: basis.deletions, serverID: serverID)
        try Self.deleteQueryOrder(db, queryKey: queryKey, serverID: serverID)
        try Self.writeQueryPage(
          db, queryKey: queryKey, serverID: serverID, documents: documents, startPosition: 0,
          skipping: deleted.ids)
        try Self.setQueryMeta(
          db, serverID: serverID, queryKey: queryKey, totalCount: totalCount,
          basis: basis.generation, stamp: .cleared)
        if !deleted.isComplete {
          try Self.markOrderStale(db, queryKey: queryKey, serverID: serverID)
        }
        return true
      }
    }
  }

  /// A later page of a fill: append `documents` at `startPosition` and upsert
  /// their rows. Leaves the staleness alone — marks since page 1 still apply to
  /// the rows it wrote.
  ///
  /// `deletions` is captured before the fill's first request, because the page
  /// source buffers and a page can carry objects from an earlier response.
  /// Documents deleted since are skipped — no `query_order` row, no `document`
  /// row — keeping the server's positions and total: the state the delete
  /// would leave had it committed just after this write. If the bounded log
  /// has evicted deletions since `deletions`, the order is marked stale for a
  /// resync.
  public func appendQueryPage(
    queryKey: QueryKey, serverID: UUID, documents: [Document],
    startPosition: Int, totalCount: UInt?, deletions: DocumentDeletionMark
  ) async throws {
    try await wrappingAsync("appendQueryPage") {
      try await writer.write { db in
        let deleted = deletionLog.deleted(since: deletions, serverID: serverID)
        try Self.writeQueryPage(
          db, queryKey: queryKey, serverID: serverID, documents: documents,
          startPosition: startPosition, skipping: deleted.ids)
        try Self.setQueryMeta(
          db, serverID: serverID, queryKey: queryKey, totalCount: totalCount,
          basis: nil, stamp: .unchanged)
        if !deleted.isComplete {
          try Self.markOrderStale(db, queryKey: queryKey, serverID: serverID)
        }
      }
    }
  }

  private static func writeQueryPage(
    _ db: GRDB.Database, queryKey: QueryKey, serverID: UUID, documents: [Document],
    startPosition: Int, skipping deleted: Set<UInt>
  ) throws {
    let kept = documents.enumerated().filter { !deleted.contains($0.element.id) }
    // Placed before the rows are written, so their placement check doesn't
    // mark this key.
    for (offset, domain) in kept {
      try QueryOrderRow(
        serverId: serverID, queryKey: queryKey.rawValue,
        position: startPosition + offset, remoteId: domain.id,
        placedModified: domain.modified?.timeIntervalSinceReferenceDate
      ).insert(db)
    }
    try writeDocumentRows(db, kept.map(\.element), serverID: serverID)
  }

  /// Rewrite a cached query's ordered membership from a Tier-0 id list (the
  /// per-saved-view / default-list membership sweep) **without** creating or
  /// modifying `document` rows. Ids are written in order, a repeat skipped —
  /// there is no FK to `document`, so an id whose object isn't cached yet
  /// becomes a skeleton row (it gets its object via R3δ / the next fill).
  /// `totalCount` records the server's full count for the scrollbar extent.
  ///
  /// Each row is placed under the cached document's `modified`.
  ///
  /// Ids deleted since `basis` was captured are left out, and positions and the
  /// total count only the rest: nothing would ever prune a skeleton row for
  /// one. If the bounded log has evicted deletions since `basis`, the order is
  /// marked stale for a resync.
  /// - Parameters:
  ///   - markComplete: pass `true` when the caller knows the rewrite is the
  ///     query's whole answer (e.g. a kept saved view's sync, which also fetches
  ///     its rows) so the list reads as complete offline even if it was never
  ///     paged by a fill.
  /// - Returns: `false`, writing nothing, if a rewrite with a newer basis has
  ///   already landed.
  @discardableResult
  public func replaceQueryOrder(
    queryKey: QueryKey, serverID: UUID, orderedIDs: [UInt], basis: QueryWriteBasis,
    markComplete: Bool = false
  ) async throws -> Bool {
    try await wrappingAsync("replaceQueryOrder") {
      try await writer.write { db in
        guard try Self.accepts(basis.generation, db, queryKey: queryKey, serverID: serverID)
        else {
          return false
        }
        let deleted = deletionLog.deleted(since: basis.deletions, serverID: serverID)
        let orderedIDs = orderedIDs.filter { !deleted.ids.contains($0) }
        try Self.deleteQueryOrder(db, queryKey: queryKey, serverID: serverID)
        let insert = try db.cachedStatement(
          sql: """
            INSERT INTO query_order (server_id, query_key, position, remote_id, placed_modified)
            VALUES (?, ?, ?, ?,
              (SELECT modified FROM document WHERE server_id = ? AND id = ?))
            """)
        for (position, id) in orderedIDs.enumerated() {
          try insert.execute(arguments: [
            serverID, queryKey.rawValue, position, id, serverID, id,
          ])
        }
        try Self.setQueryMeta(
          db, serverID: serverID, queryKey: queryKey, totalCount: UInt(orderedIDs.count),
          basis: basis.generation, stamp: markComplete ? .completed : .unchanged)
        if !deleted.isComplete {
          try Self.markOrderStale(db, queryKey: queryKey, serverID: serverID)
        }
        return true
      }
    }
  }

  private static func deleteQueryOrder(
    _ db: GRDB.Database, queryKey: QueryKey, serverID: UUID
  ) throws {
    try QueryOrderRow
      .filter(Column("server_id") == serverID && Column("query_key") == queryKey.rawValue)
      .deleteAll(db)
  }

  /// Whether a rewrite based on `basis` is at least as new as the stored order.
  private static func accepts(
    _ basis: QueryOrderGeneration, _ db: GRDB.Database, queryKey: QueryKey, serverID: UUID
  ) throws -> Bool {
    basis.value >= (try fetchQueryMeta(db, queryKey: queryKey, serverID: serverID)?.orderBasis ?? 0)
  }

  /// The key's mark counter and the deletion log's position, to be captured by
  /// a list write before its request and passed to its write as `basis`.
  public func queryWriteBasis(
    queryKey: QueryKey, serverID: UUID
  ) async throws -> QueryWriteBasis {
    let deletions = documentDeletionMark()
    return try await wrappingAsync("queryWriteBasis") {
      try await writer.read { db in
        QueryWriteBasis(
          generation: QueryOrderGeneration(
            try Self.fetchQueryMeta(db, queryKey: queryKey, serverID: serverID)?.orderGeneration
              ?? 0),
          deletions: deletions)
      }
    }
  }

  /// The deletion log's position, to be captured by a document write before
  /// its request.
  public func documentDeletionMark() -> DocumentDeletionMark {
    deletionLog.mark()
  }

  /// Stop leaving `ids` out of writes based on a mark from before their
  /// deletion: they exist again (restored from the trash).
  public func forgetDocumentDeletions(_ ids: [UInt], serverID: UUID) {
    deletionLog.forget(ids, serverID: serverID)
  }

  /// Bump one key's mark counter, leaving its order stale.
  private static func markOrderStale(
    _ db: GRDB.Database, queryKey: QueryKey, serverID: UUID
  ) throws {
    try QueryMetaRow
      .filter(Column("server_id") == serverID && Column("query_key") == queryKey.rawValue)
      .updateAll(db, Column("order_generation").set(to: Column("order_generation") + 1))
  }

  /// Mark every cached query containing `remoteID` order-stale. Over-marks: any
  /// query the document is a member of.
  public func markQueriesOrderStale(containing remoteID: UInt, serverID: UUID) async throws {
    try await wrappingAsync("markQueriesOrderStale") {
      try await writer.write {
        _ = try Self.markOrderStale(
          $0, keys: Self.queryKeys(listingAnyOf: [remoteID], serverID: serverID),
          serverID: serverID)
      }
    }
  }

  private static func queryKeys(
    listingAnyOf remoteIDs: [UInt], serverID: UUID
  ) -> QueryInterfaceRequest<String> {
    QueryOrderRow
      .select(Column("query_key"), as: String.self)
      .filter(Column("server_id") == serverID && remoteIDs.contains(Column("remote_id")))
  }

  /// Bump the mark counter of every key in `keys`, and return how many were not
  /// already stale.
  @discardableResult
  private static func markOrderStale(
    _ db: GRDB.Database, keys: QueryInterfaceRequest<String>, serverID: UUID
  ) throws -> Int {
    let marked =
      QueryMetaRow
      .filter(Column("server_id") == serverID && keys.contains(Column("query_key")))
    let newlyStale =
      try marked
      .filter(Column("order_generation") == Column("order_basis"))
      .fetchCount(db)
    try marked.updateAll(
      db, Column("order_generation").set(to: Column("order_generation") + 1))
    return newlyStale
  }

  /// Delete documents absent from the server's authoritative id set (the
  /// remote-delete reconcile), and prune their `query_order` rows from every
  /// cached list. There is no FK from `query_order` to `document` (a row may be a
  /// skeleton), so the prune is explicit — a removed id must not linger as a
  /// permanent skeleton.
  ///
  /// The ids are recorded in the deletion log, so a write based on a
  /// ``QueryWriteBasis`` or ``DocumentDeletionMark`` captured before this
  /// delete leaves them out.
  public func deleteDocuments(serverID: UUID, removedIDs: [UInt]) async throws {
    guard !removedIDs.isEmpty else { return }
    try await wrappingAsync("deleteDocuments") {
      try await writer.write { [deletionLog] in
        try Self.removeDocuments(
          $0, serverID: serverID, removedIDs: removedIDs, log: deletionLog)
      }
    }
  }

  static func removeDocuments(
    _ db: GRDB.Database, serverID: UUID, removedIDs: [UInt], log: DocumentDeletionLog
  ) throws {
    // Recorded inside the deleting transaction. SQLite serializes write
    // transactions, so a list write committing after this one sees the entry,
    // and one committing before has its rows pruned below. A rollback takes the
    // entry back out, so a document that still exists isn't left out of later
    // writes.
    let sequence = log.record(removedIDs, serverID: serverID)
    db.afterNextTransaction(
      onCommit: { _ in }, onRollback: { _ in log.discard(sequence: sequence) })
    try pruneDocumentDetail(db, serverID: serverID, documentIDs: removedIDs)
    _ =
      try DocumentRecord
      .filter(Column("server_id") == serverID && removedIDs.contains(Column("id")))
      .deleteAll(db)
    _ =
      try QueryOrderRow
      .filter(Column("server_id") == serverID && removedIDs.contains(Column("remote_id")))
      .deleteAll(db)
    // Gone on the server: nothing left to keep.
    _ =
      try KeptOfflineRecord
      .filter(Column("server_id") == serverID && removedIDs.contains(Column("document_id")))
      .deleteAll(db)
  }

  /// What an *Entire library* → *Recently browsed* downgrade resets, in one
  /// transaction: the library-coverage marker, so a later re-upgrade fills the
  /// saved views again, and the server's recorded list failures, which only the
  /// *Entire library* fill and membership sweep record and which would
  /// otherwise stay on the Offline & Sync screen. Lists, documents and files
  /// stay; the library's files are evictable from here on, and the budget
  /// pass that follows trims them.
  public func resetAfterDowngrade(serverID: UUID) async throws {
    try await wrappingAsync("resetAfterDowngrade") {
      try await writer.write { db in
        _ = try QuerySyncErrorRecord.filter(Column("server_id") == serverID).deleteAll(db)
        try Self.updateSyncState(db, serverID: serverID) { $0.libraryCoverageAt = nil }
      }
    }
  }

  // MARK: - Reads (one-shot; observations live in Database+Observe)

  /// A single cached document by `(server, id)`, or `nil` if not cached.
  public func document(serverID: UUID, id: UInt) async throws -> Document? {
    try await wrappingAsync("document(id:)") {
      try await writer.read { try Self.fetchDocument($0, serverID: serverID, id: id) }
    }
  }

  private static func fetchDocument(
    _ db: GRDB.Database, serverID: UUID, id: UInt
  ) throws -> Document? {
    try document(
      db,
      from:
        DocumentRecord
        .filter(Column("server_id") == serverID && Column("id") == id)
        .fetchOne(db))
  }

  /// A single cached document by archive serial number (resolves the ASN
  /// scanner offline via the indexed `asn` column), or `nil` if not cached.
  public func document(serverID: UUID, asn: UInt) async throws -> Document? {
    try await wrappingAsync("document(asn:)") {
      try await writer.read { try Self.fetchDocument($0, serverID: serverID, asn: asn) }
    }
  }

  private static func fetchDocument(
    _ db: GRDB.Database, serverID: UUID, asn: UInt
  ) throws -> Document? {
    try document(
      db,
      from:
        DocumentRecord
        .filter(Column("server_id") == serverID && Column("asn") == asn)
        .fetchOne(db))
  }

  /// A window of a cached query's ordered answer: the `query_order ⟕ document`
  /// left join, `ORDER BY position` with `LIMIT`/`OFFSET`. Membership ids whose
  /// object isn't cached come back as ``DocumentEntry/skeleton(id:)``; deletion
  /// gaps in `position` are invisible. The observed live form is
  /// `observeDocumentPrefix`.
  public func queryDocuments(
    queryKey: QueryKey, serverID: UUID, limit: Int, offset: Int = 0
  ) async throws -> [DocumentEntry] {
    try await wrappingAsync("queryDocuments") {
      try await writer.read {
        try Self.fetchEntries(
          $0, serverID: serverID, queryKey: queryKey.rawValue, limit: limit, offset: offset)
      }
    }
  }

  /// Every cached document id for a server — the local set the remote-delete
  /// reconcile diffs against the server's authoritative id set.
  public func allDocumentIDs(serverID: UUID) async throws -> Set<UInt> {
    try await wrappingAsync("allDocumentIDs") {
      try await writer.read { try Self.fetchAllDocumentIDs($0, serverID: serverID) }
    }
  }

  private static func fetchAllDocumentIDs(
    _ db: GRDB.Database, serverID: UUID
  ) throws -> Set<UInt> {
    try DocumentRecord
      .select(Column("id"), as: UInt.self)
      .filter(Column("server_id") == serverID)
      .fetchSet(db)
  }

  /// Baseline the changed-metadata delta from the cache: store the latest
  /// `modified` among this server's cached documents as its delta watermark and
  /// return it. Returns `nil`, storing nothing, if no cached row has one.
  ///
  /// One transaction, and a failed read or write throws: a caller that gets a
  /// date back can rely on it being the stored watermark.
  public func baselineDeltaWatermark(serverID: UUID) async throws -> Date? {
    try await wrappingAsync("baselineDeltaWatermark") {
      try await writer.write { db in
        // Read as the stored REAL: GRDB's `Date` decoding of a number assumes
        // the 1970 epoch, but the column holds reference-date seconds.
        let stamp =
          try DocumentRecord
          .select(max(Column("modified")), as: Double.self)
          .filter(Column("server_id") == serverID)
          .fetchOne(db)
        guard let stamp else { return nil }
        try Self.updateSyncState(db, serverID: serverID) { $0.deltaWatermark = stamp }
        return Date(timeIntervalSinceReferenceDate: stamp)
      }
    }
  }

  /// Which of `ids` have no cached `document` row, in order, without repeats.
  public func documentIDsWithoutRows(serverID: UUID, among ids: [UInt]) async throws -> [UInt] {
    guard !ids.isEmpty else { return [] }
    return try await wrappingAsync("documentIDsWithoutRows") {
      try await writer.read { db in
        let cached = try Set(
          DocumentRecord
            .select(Column("id"), as: UInt.self)
            .filter(Column("server_id") == serverID && ids.contains(Column("id")))
            .fetchAll(db))
        var seen: Set<UInt> = []
        return ids.filter { seen.insert($0).inserted && !cached.contains($0) }
      }
    }
  }

  /// Count of `document` rows cached for a server — a diagnostic surface (the
  /// Offline & Sync screen) so the proactive fill and the downgrade GC's
  /// effect are visible without a debugger.
  public func documentCount(serverID: UUID) async throws -> Int {
    try await wrappingAsync("documentCount") {
      try await writer.read {
        try DocumentRecord.filter(Column("server_id") == serverID).fetchCount($0)
      }
    }
  }

  /// Record that the fill owning this query paged it all the way to the end, so
  /// the cached order is the query's complete membership.
  ///
  /// Called only on a clean finish — not on cancellation, not on a failed page.
  /// The absence of the stamp is what tells the next pass the order is truncated
  /// and has to be redone; without it an interrupted fill was silently
  /// indistinguishable from a complete one.
  public func markQueryFillComplete(queryKey: QueryKey, serverID: UUID) async throws {
    try await wrappingAsync("markQueryFillComplete") {
      try await writer.write {
        try Self.stampFillComplete($0, queryKey: queryKey, serverID: serverID)
      }
    }
  }

  private static func stampFillComplete(
    _ db: GRDB.Database, queryKey: QueryKey, serverID: UUID
  ) throws {
    try setQueryMeta(
      db, serverID: serverID, queryKey: queryKey,
      totalCount: try fetchQueryMeta(db, queryKey: queryKey, serverID: serverID)?.totalCount,
      basis: nil, stamp: .completed)
  }

  /// When this query's order was last completed (by a fill or a kept saved
  /// view's sync), or `nil` if it never was (or was truncated since by a
  /// page-1 replace).
  public func queryFillCompletedAt(queryKey: QueryKey, serverID: UUID) async throws -> Date? {
    try await wrappingAsync("queryFillCompletedAt") {
      try await writer.read { try Self.fetchFilledAt($0, queryKey: queryKey, serverID: serverID) }
    }
  }

  private static func fetchFilledAt(
    _ db: GRDB.Database, queryKey: QueryKey, serverID: UUID
  ) throws -> Date? {
    try QueryMetaRow
      .filter(Column("server_id") == serverID && Column("query_key") == queryKey.rawValue)
      .fetchOne(db)?.filledAt
  }

  /// Record that a list was put on screen at `date`.
  ///
  /// Creates the `query_meta` row if there isn't one yet: a list opened before
  /// its first page lands (offline, or with page 1 still in flight) was viewed
  /// all the same, and the fill that follows must not make it read as unseen.
  ///
  /// Written through ``QueryViewedRow`` rather than `QueryMetaRow`: each record's
  /// `upsert` sets only its own columns, so page writes and this stamp can't
  /// overwrite each other.
  public func markQueryViewed(
    queryKey: QueryKey, serverID: UUID, at date: Date = Date()
  ) async throws {
    try await wrappingAsync("markQueryViewed") {
      try await writer.write { db in
        try QueryViewedRow(serverId: serverID, queryKey: queryKey.rawValue, viewedAt: date)
          .upsert(db)
      }
    }
  }

  /// When this list was last put on screen, or `nil` if it never was (or its row
  /// predates the column).
  public func queryViewedAt(queryKey: QueryKey, serverID: UUID) async throws -> Date? {
    try await wrappingAsync("queryViewedAt") {
      try await writer.read { db in
        try QueryViewedRow
          .filter(Column("server_id") == serverID && Column("query_key") == queryKey.rawValue)
          .fetchOne(db)?.viewedAt
      }
    }
  }

  /// Server total, locally-present count (reflects deletion gaps), and
  /// order-stale flag for a cached query.
  public func queryStatus(queryKey: QueryKey, serverID: UUID) async throws -> QueryStatus {
    try await wrappingAsync("queryStatus") {
      try await writer.read {
        try Self.fetchQueryStatus($0, queryKey: queryKey, serverID: serverID)
      }
    }
  }

  // MARK: - Internals (shared with Database+Observe)

  /// Map the windowed left-join rows to entries: a present `document` side is
  /// `.loaded`, an absent one (`d.id IS NULL`) is a `.skeleton`. Shared by the
  /// one-shot read and the observation.
  static func fetchEntries(
    _ db: GRDB.Database, serverID: UUID, queryKey: String, limit: Int, offset: Int
  ) throws -> [DocumentEntry] {
    let rows =
      queryKey == QueryKey.keptOffline.rawValue
      ? try Row.fetchAll(db, sql: keptOfflineWindowSQL, arguments: [serverID, limit, offset])
      : try Row.fetchAll(db, sql: queryWindowSQL, arguments: [serverID, queryKey, limit, offset])
    let records = try rows.map { row in
      (row["id"] as UInt?) != nil ? try DocumentRecord(row: row) : nil
    }
    var loaded = try documents(db, from: records.compactMap { $0 }).makeIterator()
    return zip(rows, records).map { row, record in
      record == nil ? .skeleton(id: row["remote_id"]) : .loaded(loaded.next()!)
    }
  }

  /// The windowed replay join, shared by the one-shot read and the observation.
  /// LEFT JOIN so a `query_order` id with no `document` row yields a skeleton
  /// (NULL `document` columns); `q.remote_id` always carries the id.
  static let queryWindowSQL = """
    SELECT q.remote_id, d.* FROM query_order q
    LEFT JOIN document d ON d.server_id = q.server_id AND d.id = q.remote_id
    WHERE q.server_id = ? AND q.query_key = ?
    ORDER BY q.position
    LIMIT ? OFFSET ?
    """

  static func fetchQueryStatus(
    _ db: GRDB.Database, queryKey: QueryKey, serverID: UUID
  ) throws -> QueryStatus {
    if queryKey == .keptOffline {
      return try fetchKeptOfflineStatus(db, serverID: serverID)
    }
    let meta = try fetchQueryMeta(db, queryKey: queryKey, serverID: serverID)
    let order = try Row.fetchOne(
      db,
      sql: """
        SELECT COUNT(*) AS local_count, MAX(position) AS last_position FROM query_order
        WHERE server_id = ? AND query_key = ?
        """,
      arguments: [serverID, queryKey.rawValue])
    let localCount: Int = order?["local_count"] ?? 0
    let lastPosition: Int? = order?["last_position"]
    return QueryStatus(
      totalCount: meta?.totalCount, localCount: localCount,
      orderStale: meta?.orderStale ?? false,
      isComplete: isOrderComplete(
        filledAt: meta?.filledAt, lastPosition: lastPosition, totalCount: meta?.totalCount),
      filledAt: meta?.filledAt,
      orderGeneration: QueryOrderGeneration(meta?.orderGeneration ?? 0))
  }

  /// Whether a cached order is its query's whole membership.
  ///
  /// The fill stamp alone isn't enough: an order the stamp says was filled
  /// also has to reach the server's total.
  ///
  /// Measured by the last position rather than the row count. A complete fill
  /// can hold fewer rows than the total — a document repeated across a page
  /// boundary is skipped by the `remote_id` unique key, and a remote delete
  /// prunes a row — but positions still run to the end. The one miss is
  /// conservative: a deleted *last* row reads as incomplete until the next
  /// fill.
  ///
  /// No recorded total leaves the stamp to decide.
  static func isOrderComplete(filledAt: Date?, lastPosition: Int?, totalCount: UInt?) -> Bool {
    guard filledAt != nil else { return false }
    let extent = lastPosition.map { $0 + 1 } ?? 0
    return extent >= Int(totalCount ?? 0)
  }

  static func fetchQueryMeta(
    _ db: GRDB.Database, queryKey: QueryKey, serverID: UUID
  ) throws -> QueryMetaRow? {
    try QueryMetaRow
      .filter(Column("server_id") == serverID && Column("query_key") == queryKey.rawValue)
      .fetchOne(db)
  }

  /// Deletes the per-document detail-cache siblings (`document_note`,
  /// `file_metadata`) for documents about to be removed from `document`. Must
  /// run **before** the `document` row is deleted, in the same transaction —
  /// `file_metadata` cleanup needs the still-live `versions` list. Neither
  /// detail table has an FK to `document` (only to `server`), so this is
  /// explicit bookkeeping, not a cascade.
  private static func pruneDocumentDetail(
    _ db: GRDB.Database, serverID: UUID, documentIDs: [UInt]
  ) throws {
    guard !documentIDs.isEmpty else { return }
    try DocumentNoteRecord
      .filter(Column("server_id") == serverID && documentIDs.contains(Column("document_id")))
      .deleteAll(db)

    // Include every recorded version id plus the document's own id (the
    // fallback `file_metadata` key for legacy/un-versioned documents, mirroring
    // `Document.currentVersionID`'s `self.id` fallback).
    let versionIDs =
      try DocumentRecord
      .filter(Column("server_id") == serverID && documentIDs.contains(Column("id")))
      .fetchAll(db)
      .flatMap { record -> [UInt] in
        Array(Set(record.payload.versions.map(\.id) + [record.id]))
      }
    guard !versionIDs.isEmpty else { return }
    try FileMetadataRecord
      .filter(Column("server_id") == serverID && versionIDs.contains(Column("version_id")))
      .deleteAll(db)
  }

  /// What a `query_meta` write does to the `filled_at` stamp.
  ///
  /// The stamp means *"the cached order holds this query's full membership"*
  /// (either a fill paged it to the end, or a kept saved view's sync wrote the
  /// full order after fetching its rows), so an interrupted fill doesn't read
  /// as complete.
  enum FillStamp {
    /// Page 1 of a fill has just deleted the key's whole order, so it is
    /// known-incomplete until the fill says otherwise.
    case cleared
    /// A later page, or a membership rewrite — leave whatever is recorded.
    case unchanged
    /// The fill paged to the end, or a kept view's sync wrote the full order
    /// after fetching its rows.
    case completed
  }

  /// `basis` is the generation a whole-order rewrite accounts for; `nil` keeps
  /// the stored one.
  private static func setQueryMeta(
    _ db: GRDB.Database, serverID: UUID, queryKey: QueryKey,
    totalCount: UInt?, basis: QueryOrderGeneration?, stamp: FillStamp
  ) throws {
    // A record `upsert` rewrites every column, so whatever this write doesn't
    // set is carried forward, in the caller's transaction.
    let existing = try fetchQueryMeta(db, queryKey: queryKey, serverID: serverID)
    let filledAt: Date?
    switch stamp {
    case .cleared: filledAt = nil
    case .completed: filledAt = Date()
    case .unchanged: filledAt = existing?.filledAt
    }
    try QueryMetaRow(
      serverId: serverID, queryKey: queryKey.rawValue,
      totalCount: totalCount, filledAt: filledAt,
      orderGeneration: existing?.orderGeneration ?? 0,
      orderBasis: basis?.value ?? existing?.orderBasis ?? 0
    ).upsert(db)
  }
}
