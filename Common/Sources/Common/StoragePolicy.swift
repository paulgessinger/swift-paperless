//
//  StoragePolicy.swift
//  Common
//
//  The limits that bound what the offline data takes on disk and how the
//  sweep that enforces them behaves, in one place; where each applies is
//  documented at the use.
//

import Foundation

public enum StoragePolicy {
  /// What the evictable document files (originals and archives) may take in
  /// total across servers; past it the least recently accessed go first.
  public static let documentBudgetBytes: Int64 = 500_000_000

  /// What the evictable thumbnails may take in total across servers, kept
  /// apart from the document budget so thumbnails never push out PDFs.
  /// Thumbnails of an *Entire library* server or a kept document are exempt.
  public static let thumbnailBudgetBytes: Int64 = 200_000_000

  /// The resized thumbnails the image pipeline derives, a plain
  /// least-recently-used cache next to the content store.
  public static let thumbnailVariantCacheBytes = 150 * 1024 * 1024

  /// The three limits above while the cache is kept in memory. The files are
  /// removed whenever the app leaves the screen, so they only serve one visit.
  public static let inMemoryDocumentBudgetBytes: Int64 = 50_000_000
  public static let inMemoryThumbnailBudgetBytes: Int64 = 20_000_000
  public static let inMemoryThumbnailVariantCacheBytes = 20 * 1024 * 1024

  /// A file accessed inside this window is never evicted, so a pass does not
  /// unlink a file that is on screen.
  public static let recentAccessGrace: TimeInterval = 300

  /// A file without an index row is left alone this long: a download exists
  /// on disk before the row that records it, and the Share Extension may be
  /// mid-write while the app sweeps. An hour is orders of magnitude longer
  /// than that window.
  public static let unindexedFileGrace: TimeInterval = 3600

  /// How often the sweep may run behind a reconcile.
  public static let sweepInterval: TimeInterval = 3600

  /// Accesses to one file inside this window are recorded once, so a hit
  /// never costs a write per tap.
  public static let accessCoalescing: TimeInterval = 60

  /// How long the reclaimer holds a pool's evictable total against the budget
  /// before reading it from the index again.
  public static let evictableTotalMaxAge: TimeInterval = 60

  /// How many library file downloads are handed to the system at once; the
  /// window is refilled as they finish, so the queue iOS holds stays small.
  public static let libraryDownloadWindow = 8

  /// The free space below which the library pass stops queueing downloads.
  public static let libraryDownloadFreeSpaceFloorBytes: Int64 = 1_000_000_000
}
