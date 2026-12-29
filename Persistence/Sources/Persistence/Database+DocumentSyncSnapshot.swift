import DataModel
import Foundation
import GRDB

extension Database {
  /// How many listed documents one read transaction of
  /// ``documentIDsDiffering(from:serverID:)`` compares.
  private static let comparisonSliceSize = 1000

  /// Which of `attributes` have a cached row that differs from them. Documents
  /// without a row are left out.
  ///
  /// A row is equal to its listed attributes when all of these hold:
  /// - `modified` is the stored instant;
  /// - correspondent, document type and storage path are the same ids;
  /// - the owner is the same user, where no owner and an unset owner are one;
  /// - the tags are the same set: the server orders them by name, which
  ///   changes without a new `modified`;
  /// - the same custom fields are present, each with the same value, in any
  ///   order. A field whose value the app cannot represent on either side
  ///   (``CustomFieldRawValue/unknown``) is not compared; the rest of the
  ///   document still is.
  ///
  /// Each slice of 1000 is one read transaction of three queries, so a row
  /// written between two slices is compared as it is then. Throws
  /// `CancellationError` between slices.
  public func documentIDsDiffering(
    from attributes: [DocumentSyncSnapshot], serverID: UUID
  ) async throws -> [UInt] {
    var differing: [UInt] = []
    var start = attributes.startIndex
    while start < attributes.endIndex {
      try Task.checkCancellation()
      let slice = attributes[start..<min(start + Self.comparisonSliceSize, attributes.endIndex)]
      differing += try await wrappingAsync("documentIDsDiffering") {
        try await writer.read { try Self.documentIDsDiffering($0, from: slice, serverID: serverID) }
      }
      start = slice.endIndex
    }
    return differing
  }

  private static func documentIDsDiffering(
    _ db: GRDB.Database, from listed: ArraySlice<DocumentSyncSnapshot>, serverID: UUID
  ) throws -> [UInt] {
    let ids = "[" + listed.map { String($0.id) }.joined(separator: ",") + "]"
    var cached: [UInt: CachedSnapshot] = [:]
    // `modified` is read as the stored REAL: GRDB's `Date` decoding of a
    // number assumes the 1970 epoch.
    let rows = try Row.fetchCursor(
      db.cachedStatement(
        sql: """
          SELECT id, modified, correspondent_id, document_type_id, storage_path_id, owner_id
          FROM document
          WHERE server_id = ? AND id IN (SELECT value FROM json_each(?))
          """),
      arguments: [serverID, ids])
    while let row = try rows.next() {
      cached[row[0]] = CachedSnapshot(
        modified: row[1], correspondent: row[2], documentType: row[3], storagePath: row[4],
        owner: row[5])
    }
    let tags = try Row.fetchCursor(
      db.cachedStatement(
        sql: """
          SELECT document_id, tag_id FROM document_tag
          WHERE server_id = ? AND document_id IN (SELECT value FROM json_each(?))
          """),
      arguments: [serverID, ids])
    while let row = try tags.next() {
      cached[row[0]]?.tags.insert(row[1])
    }
    let fields = try Row.fetchCursor(
      db.cachedStatement(
        sql: """
          SELECT document_id, field_id, value FROM document_custom_field
          WHERE server_id = ? AND document_id IN (SELECT value FROM json_each(?))
          ORDER BY document_id, position
          """),
      arguments: [serverID, ids])
    while let row = try fields.next() {
      cached[row[0]]?.customFields[row[1], default: []].append(row[2])
    }
    return listed.compactMap { cached[$0.id]?.differs(from: $0) == true ? $0.id : nil }
  }
}

/// What a cached document's row and child rows hold of ``DocumentSyncSnapshot``.
private struct CachedSnapshot {
  var modified: Double?
  var correspondent: UInt?
  var documentType: UInt?
  var storagePath: UInt?
  var owner: UInt?
  var tags: Set<UInt> = []
  /// Each field's values as stored JSON, in position order.
  var customFields: [UInt: [String]] = [:]

  func differs(from listed: DocumentSyncSnapshot) -> Bool {
    let listedOwner: UInt? = if case .user(let id) = listed.owner { id } else { nil }
    if modified != listed.modified?.timeIntervalSinceReferenceDate
      || correspondent != listed.correspondent || documentType != listed.documentType
      || storagePath != listed.storagePath || owner != listedOwner
      || tags != Set(listed.tags)
    {
      return true
    }
    if listed.customFields.isEmpty, customFields.isEmpty { return false }
    let listedFields = Dictionary(grouping: listed.customFields, by: \.field)
    guard listedFields.count == customFields.count else { return true }
    return listedFields.contains { field, entries in
      guard let stored = customFields[field] else { return true }
      return Self.valuesDiffer(entries.map(\.value), stored)
    }
  }

  /// Whether one field's listed values differ from its stored ones. `false`
  /// when either side holds a value the app cannot represent.
  private static func valuesDiffer(_ listed: [CustomFieldRawValue], _ stored: [String]) -> Bool {
    // The stored text is this encoding of the value the row was written from,
    // so an unchanged value is recognised without decoding it.
    guard
      let encoded = try? listed.map({
        String(decoding: try ElementStorage.encoder.encode($0), as: UTF8.self)
      })
    else { return false }
    if encoded == stored { return false }
    func decode(_ json: String) throws -> CustomFieldRawValue {
      try ElementStorage.decoder.decode(CustomFieldRawValue.self, from: Data(json.utf8))
    }
    guard let lhs = try? encoded.map(decode), let rhs = try? stored.map(decode),
      !lhs.contains(.unknown), !rhs.contains(.unknown)
    else { return false }
    return lhs != rhs
  }
}
