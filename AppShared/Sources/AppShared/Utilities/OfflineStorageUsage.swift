//
//  OfflineStorageUsage.swift
//  swift-paperless
//
//  What the offline data occupies on disk, for the Offline & Sync screen's
//  Storage section. The database measures its own files; the downloaded
//  files, texts and thumbnails are summed from the file index, no directory walk.
//

import Common
import Foundation
import Nuke
import Persistence

public struct OfflineStorageUsage: Sendable, Equatable {
  /// The SQLite cache, shared by every server.
  public var database: DiskUsage
  /// The full-text index's part of the database.
  public var textIndexBytes: Int64
  /// The indexed files. Thumbnails also carry the resized variants and
  /// whatever Nuke's `URLCache` still holds.
  public var files: FileUsage
  /// The resized variants' part of the thumbnails, which no server owns.
  public var variantBytes: Int64

  public init(
    database: DiskUsage = .zero, textIndexBytes: Int64 = 0, files: FileUsage = FileUsage(),
    variantBytes: Int64 = 0
  ) {
    self.database = database
    self.textIndexBytes = textIndexBytes
    self.files = files
    self.variantBytes = variantBytes
  }

  public var totalBytes: Int64 {
    database.bytes + files.documents.bytes + files.text.bytes + files.thumbnails.bytes
  }

  /// Measure the database's files and read the index. The file walk is
  /// blocking, so ``DocumentStore/storageUsage()`` runs this detached.
  ///
  /// Each figure is zero when it can't be reached (no database before login),
  /// so the section shows what exists instead of failing as a whole.
  static func measure(database: Database?, variants: DataCache?) async -> OfflineStorageUsage {
    var files = FileUsage()
    var textIndexBytes: Int64 = 0
    if let database {
      files = (try? await database.fileUsage()) ?? files
      textIndexBytes = (try? await database.textIndexBytes()) ?? 0
    }
    // The variants are not indexed; the cache walks its directory.
    var variantBytes: Int64 = 0
    if let variants {
      variantBytes = Int64(variants.totalAllocatedSize)
      files.thumbnails += DiskUsage(
        bytes: variantBytes, files: variants.totalCount)
    }
    // The `URLCache` is switched off wherever the content store exists, so
    // nothing adds to it any more. It is still read, because what a build from
    // before that change wrote is still on disk: the app never empties it, and
    // iOS keeps charging it to the app until it decides to evict it. It also
    // stays the only cache where there is no store at all (previews, host
    // tests). Bytes only; its on-disk layout is private, so no file count.
    files.thumbnails.bytes += Int64(DataLoader.sharedUrlCache.currentDiskUsage)
    return OfflineStorageUsage(
      database: database?.diskUsage() ?? .zero, textIndexBytes: textIndexBytes, files: files,
      variantBytes: variantBytes)
  }
}
