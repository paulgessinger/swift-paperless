//
//  ContentReclaimer.swift
//  Persistence
//
//  The process-wide owner of the cached files: the `FileIndex` the download
//  path records into, the storage budget, and the sweep that keeps the
//  `ContentStore` directory and the `file` table in step.
//

import Common
import Foundation
import os

/// Keeps the `ContentStore` and its index in step, and the budgeted files under
/// the budget.
///
/// One per process, held by the app stack: the store is a single app-group
/// directory shared by every server, and the reachable set is one query over
/// every server's documents, so a per-server sweep could not tell a removed
/// server's leftovers from another server's live files.
///
/// A pass runs three phases. *Unreferenced*: rows whose version no cached
/// document is at any more lose their file and their row. *Eviction*: per
/// ``EvictionPool``, the evictable files are removed least recently accessed
/// first until what is left fits that pool's budget. *Repair*: the directory is matched against the
/// index, so a file without a row is adopted (when a build from before the
/// index left its sidecar) or removed, and a row without a file is dropped.
/// A file is unlinked only after its row was claimed, and only if nothing
/// newer was written at that key since: a download that replaced the file
/// between the read and the unlink has recorded a newer row, which the claim
/// misses, and a newer file, which the unlink leaves alone.
public actor ContentReclaimer: FileIndex {
  public enum Reason: String, Sendable {
    case launch
    case connectionRemoved
    case overBudget
    case afterReconcile
    case manual
  }

  /// What one pass did.
  public struct Report: Sendable, Equatable {
    public var reason: Reason
    /// Rows whose version no cached document is at, dropped with their files.
    public var unreferencedRows = 0
    public var unreferencedBytes: Int64 = 0
    /// Files removed for the budget.
    public var evictedFiles = 0
    public var evictedBytes: Int64 = 0
    /// Whether the repair walk ran; an over-budget pass skips it.
    public var walked = false
    /// Files from before the index entered into it.
    public var adoptedFiles = 0
    /// Files with no row, removed.
    public var orphanFiles = 0
    public var orphanBytes: Int64 = 0
    /// Rows with no file, removed.
    public var orphanRows = 0
    /// Files with no row left alone because they were written too recently.
    public var keptRecent = 0
    /// What the evictable document files take after the pass.
    public var evictableBytes: Int64 = 0
    /// What the evictable thumbnails take after the pass.
    public var evictableThumbnailBytes: Int64 = 0

    public var removedFiles: Int { unreferencedRows + evictedFiles + orphanFiles }
    public var removedBytes: Int64 { unreferencedBytes + evictedBytes + orphanBytes }

    public init(reason: Reason) {
      self.reason = reason
    }
  }

  /// The store the files live in, or `nil` when there is none to open; then
  /// the index is written but nothing is ever unlinked.
  public nonisolated let store: ContentStore?

  private let database: Database
  private let budget: Int64
  private let thumbnailBudget: Int64
  private let now: @Sendable () -> Date

  private var current: Task<Report, Never>?
  /// Set when a run was asked for while one was in flight: that pass may have
  /// read its input before the request, so another follows.
  private var rerunRequested = false
  private var lastRun: Date?
  private var lastTouched: [ContentStore.Key: Date] = [:]
  /// Per pool, the evictable total as last summed from the index, plus what
  /// this actor stored since. Summing reads every row of the pool, so it is
  /// not done per store. What changes the total otherwise (the other process,
  /// a removed file, a mode or kept document that unpins files) shows at the
  /// next sum, at most ``StoragePolicy/evictableTotalMaxAge`` later.
  private var evictableTotals: [EvictionPool: (bytes: Int64, summedAt: Date)] = [:]

  /// - Parameter now: injectable clock, so tests can age files and accesses
  ///   without backdating them.
  public init(
    database: Database, store: ContentStore?, budget: Int64 = StoragePolicy.documentBudgetBytes,
    thumbnailBudget: Int64 = StoragePolicy.thumbnailBudgetBytes,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.database = database
    self.store = store
    self.budget = budget
    self.thumbnailBudget = thumbnailBudget
    self.now = now
  }

  // MARK: - Running

  /// Run a pass, or join the one in flight and have another follow it.
  @discardableResult
  public func run(reason: Reason) async -> Report {
    if let current {
      rerunRequested = true
      return await current.value
    }
    let task = Task { await pass(reason) }
    current = task
    let report = await task.value
    current = nil
    if rerunRequested {
      rerunRequested = false
      return await run(reason: reason)
    }
    return report
  }

  /// Run a pass if none has run for ``StoragePolicy/sweepInterval``; `nil` otherwise.
  @discardableResult
  public func runIfDue(reason: Reason) async -> Report? {
    if let lastRun, now().timeIntervalSince(lastRun) < StoragePolicy.sweepInterval {
      return nil
    }
    return await run(reason: reason)
  }

  /// Remove what a sync fetched for a server and nobody opened, as far as its
  /// mode and kept documents don't pin it, whatever the budgets. After a switch
  /// to a mode that keeps less: what is left is what the user opened, which is
  /// what it would hold had the server been in that mode all along.
  public func removeUnopenedFiles(serverID: UUID) async throws {
    guard let store else { return }
    var removed: Int64 = 0
    // Safe beside a running pass: a file is unlinked by whoever claimed its row.
    for row in try await database.claimUnopenedFiles(serverID: serverID) {
      removed += unlink(row)
    }
    store.removeEmptyDirectories()
    await compactTextIndex()
    Logger.persistence.info("Removed \(removed, privacy: .public) bytes of unopened files")
  }

  /// Remove every file of a server, or of all servers, the pinned ones and any
  /// without a row included. The next sync fetches what the modes and kept
  /// documents want.
  public func removeAllFiles(serverID: UUID?) async throws {
    try await removeAllFiles(serverID: serverID, rows: database.files(serverID: serverID))
  }

  /// `rows` are the server's as just read. One re-recorded since keeps its row
  /// and loses its file to the purge, so the repair walk follows: a row without
  /// a file would have the next sync take the file for stored.
  func removeAllFiles(serverID: UUID?, rows: [FileRecord]) async throws {
    _ = try await database.deleteFiles(rows)
    try store?.purge(serverID: serverID)
    await run(reason: .manual)
    await compactTextIndex()
    Logger.persistence.info("Removed every downloaded file on request")
  }

  /// Free what removed texts take in the index, which otherwise waits for
  /// later writes to merge it away.
  private func compactTextIndex() async {
    do {
      try await database.optimizeTextIndex()
    } catch {
      Logger.persistence.error("Compacting the text index failed: \(error)")
    }
  }

  private func pass(_ reason: Reason) async -> Report {
    var report = Report(reason: reason)
    let now = now()
    lastRun = now

    do {
      let claimed = try await database.deleteFiles(database.unreferencedFiles())
      report.unreferencedRows = claimed.count
      for row in claimed {
        report.unreferencedBytes += unlink(row)
      }
    } catch {
      Logger.persistence.error("Content reclaim: dropping unreferenced files failed: \(error)")
    }

    // Without a store nothing can be unlinked, so neither phase below has
    // anything to do.
    if let store {
      for pool in EvictionPool.allCases {
        do {
          let candidates = try await database.evictionCandidates(
            budget: budget(for: pool),
            protectAccessedAfter: now.addingTimeInterval(-StoragePolicy.recentAccessGrace),
            pool: pool)
          for row in try await database.deleteFiles(candidates) {
            report.evictedBytes += unlink(row)
            report.evictedFiles += 1
          }
        } catch {
          Logger.persistence.error("Content reclaim: eviction failed: \(error)")
        }
      }

      if reason != .overBudget {
        do {
          try await repair(store, now: now, report: &report)
        } catch {
          Logger.persistence.error("Content reclaim: repair walk failed: \(error)")
        }
      }
    }

    // The pass removed files; the next store sums again.
    evictableTotals = [:]
    report.evictableBytes = (try? await database.evictableFileBytes(pool: .documents)) ?? 0
    report.evictableThumbnailBytes =
      (try? await database.evictableFileBytes(pool: .thumbnails)) ?? 0
    Logger.persistence.info(
      "Content reclaim (\(reason.rawValue, privacy: .public)) removed \(report.removedFiles, privacy: .public) files (\(report.removedBytes, privacy: .public) bytes): \(report.unreferencedRows, privacy: .public) unreferenced, \(report.evictedFiles, privacy: .public) evicted, \(report.orphanFiles, privacy: .public) orphans; adopted \(report.adoptedFiles, privacy: .public), dropped \(report.orphanRows, privacy: .public) rows, kept \(report.keptRecent, privacy: .public) recent; \(report.evictableBytes, privacy: .public) evictable bytes left"
    )
    return report
  }

  /// Match the directory against the index.
  private func repair(_ store: ContentStore, now: Date, report: inout Report) async throws {
    report.walked = true
    let indexed = try await database.allFiles()
    let indexedKeys = Set(indexed.compactMap(\.key))
    let servers = Set(try database.allConnections().map(\.id))
    var present: Set<ContentStore.Key> = []
    var adoptions: [FileAdoption] = []

    for entry in store.inventory() {
      present.insert(entry.key)
      if indexedKeys.contains(entry.key) {
        // The row is the record now; a sidecar left over is just a file.
        if entry.hasLegacySidecar { store.removeLegacySidecar(for: entry.key) }
        continue
      }
      guard servers.contains(entry.key.serverID) else {
        // Nothing can be mid-write for a server that no longer exists.
        report.orphanBytes += unlink(entry.key)
        report.orphanFiles += 1
        continue
      }
      if entry.hasLegacySidecar, let sidecar = store.readLegacySidecar(for: entry.key) {
        adoptions.append(
          FileAdoption(
            key: entry.key, size: entry.size, modified: sidecar.modified,
            storedAt: sidecar.writtenAt,
            lastAccessedAt: sidecar.writtenAt))
        continue
      }
      // No row and no record of what it is. A download lands on disk before
      // its row is written, possibly from the other process, so only an aged
      // file is an orphan.
      if let youngest = entry.youngestModification,
        now.timeIntervalSince(youngest) < StoragePolicy.unindexedFileGrace
      {
        report.keptRecent += 1
      } else {
        report.orphanBytes += unlink(entry.key)
        report.orphanFiles += 1
      }
    }

    if !adoptions.isEmpty {
      let unresolved = Set(try await database.adoptFiles(adoptions))
      for adoption in adoptions {
        store.removeLegacySidecar(for: adoption.key)
        if unresolved.contains(adoption.key) {
          report.orphanBytes += unlink(adoption.key)
          report.orphanFiles += 1
        } else {
          report.adoptedFiles += 1
        }
      }
    }

    let fileless = indexed.filter { $0.key.map { !present.contains($0) } ?? true }
    report.orphanRows = try await database.deleteFiles(fileless).count

    store.removeEmptyDirectories()
  }

  /// Remove the file behind a claimed row, unless a newer one has taken its
  /// place; returns the bytes it held.
  private func unlink(_ row: FileRecord) -> Int64 {
    guard let key = row.key, let store else { return 0 }
    return store.delete(
      key, ifNotModifiedAfter: Date(timeIntervalSinceReferenceDate: row.storedAt)) ?? 0
  }

  /// Remove a file no row claims; returns the bytes it held.
  private func unlink(_ key: ContentStore.Key) -> Int64 {
    guard let store else { return 0 }
    let size = store.size(of: key) ?? 0
    try? store.delete(key)
    return size
  }

  private func budget(for pool: EvictionPool) -> Int64 {
    switch pool {
    case .documents: budget
    case .thumbnails: thumbnailBudget
    }
  }

  // MARK: - FileIndex

  public func isFresh(_ key: ContentStore.Key, modified: Date) async throws -> Bool {
    try await database.freshFile(key, modified: modified) != nil
  }

  public func storedChecksum(_ key: ContentStore.Key) async throws -> String? {
    try await database.storedFile(key)?.checksum
  }

  /// Records the row and, when the evictable total of its pool has gone over
  /// that pool's budget, starts a pass to bring it back under.
  public func recordStore(
    _ key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?, checksum: String?,
    storedAt: Date, accessed: Bool
  ) async throws {
    try await record(
      key, documentID: documentID, size: size, modified: modified, checksum: checksum,
      storedAt: storedAt, accessed: accessed, text: nil)
  }

  /// Also indexes the text with its row.
  public func recordText(
    _ text: String, at key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?,
    checksum: String?, storedAt: Date, accessed: Bool
  ) async throws {
    try await record(
      key, documentID: documentID, size: size, modified: modified, checksum: checksum,
      storedAt: storedAt, accessed: accessed, text: text)
  }

  private func record(
    _ key: ContentStore.Key, documentID: UInt, size: Int64, modified: Date?, checksum: String?,
    storedAt: Date, accessed: Bool, text: String?
  ) async throws {
    let added = try await database.recordFile(
      key, documentID: documentID, size: size, modified: modified, checksum: checksum,
      storedAt: storedAt, lastAccessedAt: accessed ? storedAt : nil, text: text)
    guard let added else { return }
    let pool = EvictionPool(kind: key.kind)
    if try await evictableTotal(of: pool, afterAdding: added) > budget(for: pool) {
      Task { await run(reason: .overBudget) }
    }
  }

  /// The evictable total of `pool` after a store that changed it by `added`.
  private func evictableTotal(of pool: EvictionPool, afterAdding added: Int64) async throws
    -> Int64
  {
    let now = now()
    if let known = evictableTotals[pool],
      now.timeIntervalSince(known.summedAt) < StoragePolicy.evictableTotalMaxAge
    {
      evictableTotals[pool] = (known.bytes + added, known.summedAt)
      return known.bytes + added
    }
    // Summed after the store, so `added` is in it.
    let bytes = try await database.evictableFileBytes(pool: pool)
    evictableTotals[pool] = (bytes, now)
    return bytes
  }

  public func recordAccess(_ key: ContentStore.Key, at date: Date) async throws {
    if let last = lastTouched[key], date.timeIntervalSince(last) < StoragePolicy.accessCoalescing {
      return
    }
    lastTouched[key] = date
    try await database.touchFile(key, at: date)
  }

  public func forget(_ key: ContentStore.Key) async throws {
    try await database.deleteFile(key)
  }
}
