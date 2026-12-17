//
//  FileIndex.swift
//  Common
//
//  What the download path needs from the index of cached files. The index
//  itself is a database table in Persistence; Networking only sees this.
//

import Foundation

/// The index of the files a ``ContentStore`` holds. A file is written to the
/// store first and recorded here second, so a row always has a file behind it
/// unless the file was removed from under it, which the repair walk corrects.
public protocol FileIndex: Sendable {
  /// Whether the file at `key` was fetched against exactly `modified`.
  func isFresh(_ key: ContentStore.Key, modified: Date) async throws -> Bool

  /// The checksum recorded with the file at `key`, whether or not it is fresh.
  func storedChecksum(_ key: ContentStore.Key) async throws -> String?

  /// Record the file now at `key`, replacing any earlier entry.
  ///
  /// - Parameter accessed: whether the file was fetched to be shown, which
  ///   counts as an access for the storage budget's order. A sync passes
  ///   `false`, which keeps the last access of an entry it replaces.
  func recordStore(
    _ key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?, checksum: String?,
    storedAt: Date, accessed: Bool
  ) async throws

  /// Record the text now at `key` like ``recordStore(_:documentID:size:modified:checksum:storedAt:accessed:)``,
  /// with the text itself, for an index that searches it.
  func recordText(
    _ text: String, at key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?,
    checksum: String?, storedAt: Date, accessed: Bool
  ) async throws

  /// Note that the file at `key` was served, for the storage budget's
  /// least-recently-used order.
  func recordAccess(_ key: ContentStore.Key, at date: Date) async throws

  /// Drop the entry for `key`, whose file the caller has removed.
  func forget(_ key: ContentStore.Key) async throws
}

extension FileIndex {
  /// For an index that doesn't search texts.
  public func recordText(
    _ text: String, at key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?,
    checksum: String?, storedAt: Date, accessed: Bool
  ) async throws {
    try await recordStore(
      key, documentID: documentID, size: size, modified: modified, checksum: checksum,
      storedAt: storedAt, accessed: accessed)
  }
}
