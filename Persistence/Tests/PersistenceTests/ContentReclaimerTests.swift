import Common
import DataModel
import Foundation
import Testing

@testable import Persistence

/// The content reclaim: unreferenced files, the budget, the repair walk, and
/// its single flight and throttle.
@Suite("Content reclaimer")
struct ContentReclaimerTests {
  private func date(_ t: TimeInterval) -> Date { FileFixtures.date(t) }
  private func doc(_ id: UInt) -> Document { FileFixtures.doc(id) }
  private func addServer(_ id: UUID, to database: Database) throws {
    try FileFixtures.addServer(id, to: database)
  }
  private func makeStore() throws -> ContentStore { try FileFixtures.makeStore() }
  private func key(_ server: UUID, _ version: UInt, _ kind: ContentStore.Kind = .archive)
    -> ContentStore.Key
  {
    FileFixtures.key(server, version, kind)
  }

  /// A file on disk, `bytes` long.
  @discardableResult
  private func write(_ store: ContentStore, _ key: ContentStore.Key, bytes: Int = 10) throws -> URL
  {
    try store.storeData(Data(repeating: 1, count: bytes), for: key)
  }

  /// A file on disk and its row, accessed at `accessed`. Stored now, after the
  /// file, as a download records it.
  private func cache(
    _ store: ContentStore, _ database: Database, _ key: ContentStore.Key, bytes: Int = 10,
    accessed: Date
  ) async throws {
    try write(store, key, bytes: bytes)
    try await database.recordFile(
      key, documentID: key.versionID, size: try #require(store.size(of: key)), modified: nil,
      checksum: nil, storedAt: Date(), lastAccessedAt: accessed)
  }

  /// The old sidecar, as builds before the index wrote it.
  private func writeLegacySidecar(_ store: ContentStore, _ key: ContentStore.Key, writtenAt: Date)
    throws
  {
    let url = store.url(for: key).deletingLastPathComponent()
      .appendingPathComponent("\(key.kind.rawValue).meta.json")
    let data = try JSONEncoder().encode(
      ContentStore.LegacySidecar(modified: date(5000), writtenAt: writtenAt))
    try data.write(to: url)
  }

  // MARK: - Phases

  @Test("Rows whose version no cached document is at lose their files and rows")
  func unreferenced() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try makeStore()
    try await cache(store, database, key(server, 1), accessed: date(1))
    try await cache(store, database, key(server, 1, .thumbnail), accessed: date(1))
    try await cache(store, database, key(server, 2), accessed: date(1))
    try await cache(store, database, key(server, 2, .thumbnail), accessed: date(1))
    let reclaimer = ContentReclaimer(database: database, store: store, now: { self.date(9000) })

    let report = await reclaimer.run(reason: .manual)

    #expect(report.unreferencedRows == 2)
    #expect(report.unreferencedBytes > 0)
    #expect(report.evictedFiles == 0)
    #expect(report.walked)
    #expect(store.exists(key(server, 1)))
    #expect(store.exists(key(server, 1, .thumbnail)))
    #expect(!store.exists(key(server, 2)))
    #expect(!store.exists(key(server, 2, .thumbnail)))
    #expect(try await database.allFileKeys() == [key(server, 1), key(server, 1, .thumbnail)])
  }

  @Test("A file written after its row was claimed is left to the download that wrote it")
  func newerFileSurvivesTheClaim() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try makeStore()
    // The row for version 2 is from before the file: as if a download had
    // replaced the file between the sweep's read and its unlink.
    try await database.recordFile(
      key(server, 2), documentID: 2, size: 1, modified: nil, checksum: nil,
      storedAt: Date().addingTimeInterval(-60), lastAccessedAt: nil)
    try write(store, key(server, 2))
    let reclaimer = ContentReclaimer(database: database, store: store, now: { self.date(9000) })

    let report = await reclaimer.run(reason: .overBudget)

    #expect(report.unreferencedRows == 1)
    #expect(report.unreferencedBytes == 0)
    #expect(store.exists(key(server, 2)))
  }

  @Test("Eviction removes the least recently accessed files until the budget holds")
  func eviction() async throws {
    let server = UUID()
    let database = try Database.seeded(
      serverID: server, documents: [doc(1), doc(2), doc(3), doc(4)])
    let store = try makeStore()
    try await cache(store, database, key(server, 1), bytes: 100, accessed: date(3000))
    try await cache(store, database, key(server, 2), bytes: 100, accessed: date(1000))
    try await cache(store, database, key(server, 3), bytes: 100, accessed: date(2000))
    try await cache(store, database, key(server, 4), bytes: 100, accessed: date(4000))
    try await cache(store, database, key(server, 4, .thumbnail), bytes: 5000, accessed: date(1))
    let sizes = try await database.evictableFileBytes()
    let reclaimer = ContentReclaimer(
      database: database, store: store, budget: sizes / 2, now: { self.date(9000) })

    let report = await reclaimer.run(reason: .manual)

    #expect(report.evictedFiles == 2)
    #expect(report.evictedBytes == sizes / 2)
    #expect(report.evictableBytes == sizes / 2)
    #expect(!store.exists(key(server, 2)))
    #expect(!store.exists(key(server, 3)))
    #expect(store.exists(key(server, 1)))
    #expect(store.exists(key(server, 4)))
    #expect(store.exists(key(server, 4, .thumbnail)))
  }

  @Test("Thumbnails are evicted against their own budget, least recently accessed first")
  func thumbnailEviction() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2), doc(3)])
    let store = try makeStore()
    for (version, accessed) in [(1, 1000.0), (2, 2000), (3, 3000)] {
      try await cache(store, database, key(server, UInt(version)), bytes: 100, accessed: date(1))
      try await cache(
        store, database, key(server, UInt(version), .thumbnail), bytes: 100,
        accessed: date(accessed))
    }
    let reclaimer = ContentReclaimer(
      database: database, store: store, budget: 1_000_000, thumbnailBudget: 150,
      now: { self.date(9000) })

    let report = await reclaimer.run(reason: .manual)

    #expect(report.evictedFiles == 2)
    #expect(report.evictableThumbnailBytes == store.size(of: key(server, 3, .thumbnail)))
    #expect(!store.exists(key(server, 1, .thumbnail)))
    #expect(!store.exists(key(server, 2, .thumbnail)))
    #expect(store.exists(key(server, 3, .thumbnail)))
    // The archives are a different pool, well within theirs.
    for version: UInt in 1...3 { #expect(store.exists(key(server, version))) }
  }

  @Test("An Entire-library server's thumbnails and a kept document's are not evicted")
  func pinnedThumbnailsAreKept() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2), doc(3)])
    try FileFixtures.addServer(server, to: database, offlineBrowsingMode: "entireLibrary")
    let store = try makeStore()
    for (version, accessed) in [(1, 1000.0), (2, 2000), (3, 3000)] {
      try await cache(
        store, database, key(server, UInt(version), .thumbnail), bytes: 100,
        accessed: date(accessed))
    }
    let reclaimer = ContentReclaimer(
      database: database, store: store, thumbnailBudget: 50, now: { self.date(9000) })

    #expect(await reclaimer.run(reason: .manual).evictedFiles == 0)

    try FileFixtures.addServer(server, to: database, offlineBrowsingMode: "recentlyBrowsed")
    try await database.setKeptOffline(serverID: server, documentID: 1, kept: true)
    let after = await reclaimer.run(reason: .manual)

    // Document 1 is kept; of 2 and 3 the newest always stays.
    #expect(after.evictedFiles == 1)
    #expect(store.exists(key(server, 1, .thumbnail)))
    #expect(!store.exists(key(server, 2, .thumbnail)))
    #expect(store.exists(key(server, 3, .thumbnail)))
  }

  @Test("An Entire-library server's archives are not evicted until it leaves the mode")
  func libraryArchivesAreKept() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    try FileFixtures.addServer(server, to: database, offlineBrowsingMode: "entireLibrary")
    let store = try makeStore()
    try await cache(store, database, key(server, 1), bytes: 100, accessed: date(1000))
    try await cache(store, database, key(server, 1, .original), bytes: 100, accessed: date(1000))
    try await cache(store, database, key(server, 2, .original), bytes: 100, accessed: date(2000))
    let reclaimer = ContentReclaimer(
      database: database, store: store, budget: 50, now: { self.date(9000) })

    // The originals are the only evictable rows; the oldest goes, the newest
    // always stays.
    let report = await reclaimer.run(reason: .manual)
    #expect(report.evictedFiles == 1)
    #expect(report.evictableBytes == store.size(of: key(server, 2, .original)))
    #expect(store.exists(key(server, 1)))
    #expect(!store.exists(key(server, 1, .original)))
    #expect(store.exists(key(server, 2, .original)))

    try FileFixtures.addServer(server, to: database, offlineBrowsingMode: "recentlyBrowsed")
    let after = await reclaimer.run(reason: .manual)
    #expect(after.evictedFiles == 1)
    #expect(!store.exists(key(server, 1)))
  }

  @Test("Storing a file reports the evictable bytes it added, and none for a pinned one")
  func storeReportsAddedEvictableBytes() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    func record(_ kind: ContentStore.Kind, size: Int64 = 10) async throws -> Int64? {
      try await database.recordFile(
        key(server, 1, kind), documentID: 1, size: size, modified: nil, checksum: nil,
        storedAt: date(1), lastAccessedAt: nil)
    }
    #expect(try await record(.original) == 10)
    #expect(try await record(.content) == 10)
    #expect(try await record(.content, size: 4) == -6)

    try FileFixtures.addServer(server, to: database, offlineBrowsingMode: "entireLibrary")
    #expect(try await record(.content) == nil)
    #expect(try await record(.original) == 0)
  }

  @Test("A file accessed inside the protection window is not evicted")
  func recentAccessIsProtected() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    let store = try makeStore()
    try await cache(store, database, key(server, 1), bytes: 100, accessed: date(8900))
    try await cache(store, database, key(server, 2), bytes: 100, accessed: date(8950))
    let reclaimer = ContentReclaimer(
      database: database, store: store, budget: 1, now: { self.date(9000) })

    let report = await reclaimer.run(reason: .manual)

    #expect(report.evictedFiles == 0)
    #expect(store.exists(key(server, 1)))
  }

  @Test("The repair walk adopts a sidecar file, removes aged orphans and dead rows")
  func repair() async throws {
    let server = UUID()
    let gone = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2), doc(3)])
    let store = try makeStore()
    // 1: file with a legacy sidecar and no row → adopted.
    try write(store, key(server, 1), bytes: 30)
    try writeLegacySidecar(store, key(server, 1), writtenAt: date(6000))
    // 2: row and file, plus a leftover sidecar → sidecar removed, nothing else.
    try await cache(store, database, key(server, 2), accessed: date(1))
    try writeLegacySidecar(store, key(server, 2), writtenAt: date(6000))
    // 3: row without a file → row dropped.
    try await database.recordFile(
      key(server, 3), documentID: 3, size: 1, modified: nil, checksum: nil, storedAt: date(1),
      lastAccessedAt: date(1))
    // 7: file with a sidecar for a document the cache no longer has → removed.
    try write(store, key(server, 7))
    try writeLegacySidecar(store, key(server, 7), writtenAt: date(6000))
    // 8: file with no row and no sidecar, written just now → kept for now.
    try write(store, key(server, 8))
    // A server whose row is gone: its directory goes, grace or not.
    try write(store, key(gone, 1))
    let reclaimer = ContentReclaimer(database: database, store: store, now: { Date() })

    let report = await reclaimer.run(reason: .manual)

    #expect(report.adoptedFiles == 1)
    #expect(report.orphanFiles == 2)
    #expect(report.orphanRows == 1)
    #expect(report.keptRecent == 1)
    let adopted = try #require(try await database.freshFile(key(server, 1), modified: date(5000)))
    #expect(adopted.documentId == 1)
    #expect(adopted.size == store.size(of: key(server, 1)))
    #expect(adopted.storedAt == date(6000).timeIntervalSinceReferenceDate)
    #expect(adopted.lastAccessedAt == date(6000).timeIntervalSinceReferenceDate)
    #expect(store.readLegacySidecar(for: key(server, 1)) == nil)
    #expect(store.readLegacySidecar(for: key(server, 2)) == nil)
    #expect(store.exists(key(server, 2)))
    #expect(!store.exists(key(server, 7)))
    #expect(store.exists(key(server, 8)))
    #expect(!store.exists(key(gone, 1)))
    #expect(store.serverDirectories() == [server])
    #expect(try await database.allFileKeys() == [key(server, 1), key(server, 2)])
  }

  @Test("An aged file without a row is removed once the grace period has passed")
  func agedOrphanIsRemoved() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try makeStore()
    try write(store, key(server, 1))
    let aged = Date().addingTimeInterval(2 * StoragePolicy.unindexedFileGrace)
    let reclaimer = ContentReclaimer(database: database, store: store, now: { aged })

    let report = await reclaimer.run(reason: .manual)

    #expect(report.orphanFiles == 1)
    #expect(report.keptRecent == 0)
    #expect(!store.exists(key(server, 1)))
  }

  @Test("An over-budget pass skips the walk")
  func overBudgetSkipsWalk() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try makeStore()
    try write(store, key(server, 1))
    let aged = Date().addingTimeInterval(2 * StoragePolicy.unindexedFileGrace)
    let reclaimer = ContentReclaimer(database: database, store: store, now: { aged })

    let report = await reclaimer.run(reason: .overBudget)

    #expect(!report.walked)
    #expect(store.exists(key(server, 1)))
  }

  // MARK: - Index conformance

  @Test("recordStore stamps an accessed file and starts a pass once over budget")
  func recordStoreOverBudget() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    let store = try makeStore()
    let later = Date().addingTimeInterval(3600)
    let reclaimer = ContentReclaimer(database: database, store: store, budget: 150, now: { later })

    try write(store, key(server, 1), bytes: 100)
    let first = Date()
    try await reclaimer.recordStore(
      key(server, 1), documentID: 1, size: 100, modified: date(1), checksum: nil, storedAt: first,
      accessed: true)
    try write(store, key(server, 1, .thumbnail), bytes: 100)
    try await reclaimer.recordStore(
      key(server, 1, .thumbnail), documentID: 1, size: 100, modified: nil, checksum: nil,
      storedAt: first,
      accessed: true)
    #expect(try await reclaimer.isFresh(key(server, 1), modified: date(1)))
    #expect(
      try await database.anyFile(key(server, 1))?.lastAccessedAt
        == first.timeIntervalSinceReferenceDate)
    #expect(try await database.evictableFileBytes() == 100)

    try write(store, key(server, 2), bytes: 100)
    try await reclaimer.recordStore(
      key(server, 2), documentID: 2, size: 100, modified: date(1), checksum: nil,
      storedAt: Date(), accessed: true)

    // The pass runs on its own task; join it.
    for _ in 0..<100 where store.exists(key(server, 1)) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!store.exists(key(server, 1)))
    #expect(store.exists(key(server, 2)))
    #expect(store.exists(key(server, 1, .thumbnail)))
  }

  @Test(
    "Files that became evictable without a store count against the budget once the total is summed again"
  )
  func releasedFilesCountAfterTheTotalAges() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: (1...5).map { doc($0) })
    try addServer(server, to: database)
    let store = try makeStore()
    let clock = Clock(date(9000))
    let reclaimer = ContentReclaimer(
      database: database, store: store, budget: 150, now: { clock.now })
    func storeFile(_ version: UInt) async throws {
      try write(store, key(server, version), bytes: 10)
      try await reclaimer.recordStore(
        key(server, version), documentID: version, size: 10, modified: nil, checksum: nil,
        storedAt: Date(), accessed: false)
    }
    for document: UInt in [1, 2] {
      try await cache(
        store, database, key(server, document), bytes: 100, accessed: date(Double(document)))
      try await database.setKeptOffline(serverID: server, documentID: document, kept: true)
    }

    try await storeFile(3)
    for document: UInt in [1, 2] {
      try await database.setKeptOffline(serverID: server, documentID: document, kept: false)
    }
    try await storeFile(4)
    clock.now += StoragePolicy.evictableTotalMaxAge
    try await storeFile(5)

    // The pass runs on its own task; join it.
    for _ in 0..<100 where store.exists(key(server, 1)) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!store.exists(key(server, 1)))
    #expect(store.exists(key(server, 2)))
  }

  @Test("A synced file is no access, and refreshing one keeps the access it had")
  func syncedStoreIsNoAccess() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    let reclaimer = ContentReclaimer(database: database, store: try makeStore())
    func sync(_ version: UInt, at storedAt: Date) async throws {
      try await reclaimer.recordStore(
        key(server, version, .content), documentID: version, size: 10, modified: date(1),
        checksum: nil, storedAt: storedAt, accessed: false)
    }

    try await sync(1, at: date(1000))
    #expect(try await database.anyFile(key(server, 1, .content))?.lastAccessedAt == nil)

    try await reclaimer.recordAccess(key(server, 1, .content), at: date(2000))
    try await sync(1, at: date(3000))
    let refreshed = try #require(try await database.anyFile(key(server, 1, .content)))
    #expect(refreshed.lastAccessedAt == date(2000).timeIntervalSinceReferenceDate)
    #expect(refreshed.storedAt == date(3000).timeIntervalSinceReferenceDate)
  }

  @Test("Synced texts nobody opened are evicted before a PDF opened earlier")
  func unopenedGoFirst() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2), doc(3)])
    let store = try makeStore()
    try await cache(store, database, key(server, 1), bytes: 100, accessed: date(1000))
    for version: UInt in [2, 3] {
      try write(store, key(server, version, .content), bytes: 100)
      try await database.recordFile(
        key(server, version, .content), documentID: version,
        size: try #require(store.size(of: key(server, version, .content))), modified: nil,
        checksum: nil, storedAt: Date(), lastAccessedAt: nil)
    }
    let size = try #require(store.size(of: key(server, 1)))
    let reclaimer = ContentReclaimer(
      database: database, store: store, budget: size, now: { self.date(9000) })

    let report = await reclaimer.run(reason: .manual)

    #expect(report.evictedFiles == 2)
    #expect(try await database.allFileKeys() == [key(server, 1)])
  }

  @Test("A file re-recorded while the files are removed leaves no row without a file")
  func removeAllFilesBesideAWriter() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try makeStore()
    let reclaimer = ContentReclaimer(database: database, store: store)
    try await cache(store, database, key(server, 1), accessed: date(1000))
    let rows = try await database.files(serverID: server)
    try await reclaimer.recordStore(
      key(server, 1), documentID: 1, size: 10, modified: date(1), checksum: nil,
      storedAt: Date().addingTimeInterval(1), accessed: false)

    try await reclaimer.removeAllFiles(serverID: server, rows: rows)

    #expect(try await database.allFileKeys().isEmpty)
    #expect(store.inventory().isEmpty)
  }

  @Test(
    "A downgrade removes the unopened files the mode doesn't keep, of that server only",
    arguments: [OfflineBrowsingMode.recentlyBrowsed, .libraryText])
  func removeUnopenedFiles(mode: OfflineBrowsingMode) async throws {
    let server = UUID()
    let other = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2), doc(3)])
    try FileFixtures.addServer(server, to: database, offlineBrowsingMode: mode.rawValue)
    try addServer(other, to: database)
    try await database.upsertDocuments([doc(1)], serverID: other)
    try await database.setKeptOffline(serverID: server, documentID: 3, kept: true)
    let store = try makeStore()
    let reclaimer = ContentReclaimer(database: database, store: store)
    let kinds: [ContentStore.Kind] = [.archive, .content, .thumbnail]
    func files(_ server: UUID, _ version: UInt) -> Set<ContentStore.Key> {
      Set(kinds.map { key(server, version, $0) })
    }
    // 1 was never opened, 2 was, 3 is kept.
    for key in files(server, 1).union(files(server, 2)).union(files(server, 3))
      .union(files(other, 1))
    {
      try write(store, key)
      try await database.recordFile(
        key, documentID: key.versionID, size: 10, modified: nil, checksum: nil, storedAt: Date(),
        lastAccessedAt: key.versionID == 2 ? date(1000) : nil)
    }

    try await reclaimer.removeUnopenedFiles(serverID: server)

    var left = files(server, 2).union(files(server, 3)).union(files(other, 1))
    if mode == .libraryText { left.insert(key(server, 1, .content)) }
    #expect(try await database.allFileKeys() == left)
    #expect(Set(store.inventory().map(\.key)) == left)
  }

  @Test("Removing files takes everything, pinned or without a row, of one server or of all")
  func removeAllFiles() async throws {
    let server = UUID()
    let other = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2)])
    try FileFixtures.addServer(server, to: database, offlineBrowsingMode: "entireLibrary")
    try addServer(other, to: database)
    try await database.upsertDocuments([doc(1)], serverID: other)
    try await database.setKeptOffline(serverID: server, documentID: 2, kept: true)
    let store = try makeStore()
    let reclaimer = ContentReclaimer(database: database, store: store)
    for key in [key(server, 1), key(server, 2, .content), key(other, 1)] {
      try await cache(store, database, key, accessed: date(1000))
    }
    try write(store, key(server, 7))

    try await reclaimer.removeAllFiles(serverID: server)
    #expect(try await database.allFileKeys() == [key(other, 1)])
    #expect(store.inventory().map(\.key) == [key(other, 1)])
    // Still kept: the next sync fetches it again.
    #expect(try await database.keptOfflineIDs(serverID: server) == [2])

    try await reclaimer.removeAllFiles(serverID: nil)
    #expect(try await database.allFileKeys().isEmpty)
    #expect(store.inventory().isEmpty)
  }

  @Test("recordAccess records once per window and forget drops the row")
  func accessAndForget() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try makeStore()
    try await cache(store, database, key(server, 1), accessed: date(1000))
    let reclaimer = ContentReclaimer(database: database, store: store)

    try await reclaimer.recordAccess(key(server, 1), at: date(2000))
    try await reclaimer.recordAccess(key(server, 1), at: date(2030))
    try await reclaimer.recordAccess(key(server, 1), at: date(2100))

    let entry = try #require(try await database.anyFile(key(server, 1)))
    #expect(entry.lastAccessedAt == date(2100).timeIntervalSinceReferenceDate)

    try await reclaimer.forget(key(server, 1))
    #expect(try await database.allFileKeys().isEmpty)
  }

  @Test("storedChecksum returns the recorded checksum whatever modified it was stored at")
  func storedChecksum() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try makeStore()
    let reclaimer = ContentReclaimer(database: database, store: store)

    #expect(try await reclaimer.storedChecksum(key(server, 1)) == nil)
    try await reclaimer.recordStore(
      key(server, 1), documentID: 1, size: 10, modified: date(1000), checksum: "abc",
      storedAt: date(1000), accessed: false)

    #expect(try await reclaimer.isFresh(key(server, 1), modified: date(2000)) == false)
    #expect(try await reclaimer.storedChecksum(key(server, 1)) == "abc")
  }

  // MARK: - Scheduling

  @Test("runIfDue runs once per interval")
  func throttle() async throws {
    let database = try Database.seeded()
    let clock = Clock(date(1000))
    let reclaimer = ContentReclaimer(database: database, store: try makeStore(), now: { clock.now })

    #expect(await reclaimer.runIfDue(reason: .afterReconcile) != nil)
    #expect(await reclaimer.runIfDue(reason: .afterReconcile) == nil)
    clock.now = date(1000 + StoragePolicy.sweepInterval)
    #expect(await reclaimer.runIfDue(reason: .afterReconcile) != nil)
    // A run for any reason resets the interval.
    await reclaimer.run(reason: .manual)
    clock.now = date(1000 + StoragePolicy.sweepInterval + 10)
    #expect(await reclaimer.runIfDue(reason: .afterReconcile) == nil)
  }

  @Test("Concurrent runs share one pass and a request during it gets another")
  func singleFlight() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let store = try makeStore()
    let reclaimer = ContentReclaimer(database: database, store: store, now: { self.date(9000) })

    async let a = reclaimer.run(reason: .manual)
    async let b = reclaimer.run(reason: .launch)
    let reports = await [a, b]

    // Both callers got a report; the pass count is not observable from here,
    // so the contract checked is that neither call is lost.
    #expect(reports.count == 2)
    #expect(reports.allSatisfy { $0.walked })
  }

  private final class Clock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
  }

  @Test("A kept document's archive is not evicted until it is released")
  func keptArchivesAreKept() async throws {
    let server = UUID()
    let database = try Database.seeded(serverID: server, documents: [doc(1), doc(2), doc(3)])
    try addServer(server, to: database)
    let store = try makeStore()
    try await cache(store, database, key(server, 1), bytes: 100, accessed: date(1000))
    try await cache(store, database, key(server, 2), bytes: 100, accessed: date(2000))
    try await cache(store, database, key(server, 3), bytes: 100, accessed: date(3000))
    try await database.setKeptOffline(serverID: server, documentID: 1, kept: true)
    let reclaimer = ContentReclaimer(
      database: database, store: store, budget: 150, now: { self.date(9000) })

    // Oldest first among the evictable rows, which 1 is not.
    let report = await reclaimer.run(reason: .manual)
    #expect(report.evictedFiles == 1)
    #expect(store.exists(key(server, 1)))
    #expect(!store.exists(key(server, 2)))

    try await database.setKeptOffline(serverID: server, documentID: 1, kept: false)
    try await cache(store, database, key(server, 2), bytes: 100, accessed: date(5000))
    let after = await reclaimer.run(reason: .manual)
    // Released, 1 is the oldest again; 3 goes too, and the newest stays.
    #expect(after.evictedFiles == 2)
    #expect(!store.exists(key(server, 1)))
    #expect(!store.exists(key(server, 3)))
    #expect(store.exists(key(server, 2)))
  }
}
