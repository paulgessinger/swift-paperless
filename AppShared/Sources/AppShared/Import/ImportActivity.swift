import DataModel
import Foundation
import Observation
import Persistence
import os

/// One row of the Uploads screen: a pending import, with the server task
/// processing it once there is one.
public struct ImportActivityItem: Identifiable, Sendable, Equatable {
  /// Why an item waits for the user.
  public enum Attention: Sendable, Hashable {
    /// Queued for a server that wants a sign-in first.
    case signIn
    /// The upload failed.
    case failed
    /// The server's task failed.
    case rejected
    /// The server refused the file as a duplicate of this document.
    case duplicate(of: UInt)
    /// Accepted, but the task has shown no end for too long.
    case unconfirmed
  }

  public var id: UUID { pending.id }
  public var serverID: UUID { pending.record.serverId }
  public let pending: PendingImport
  /// The server's task processing the import, while the server lists it.
  public let task: PaperlessTask?
  /// Bytes sent, while this process uploads the import.
  public let progress: ImportUploadEngine.Progress?
  public let attention: Attention?

  /// A draft the Share Extension created and did not finish.
  public var isLeftByShareExtension: Bool {
    pending.record.state == .draft && pending.record.origin == .shareExtension
  }
}

/// The pending imports, grouped as the Uploads screen shows them.
public struct ImportActivitySnapshot: Sendable, Equatable {
  public enum Section: Sendable, CaseIterable {
    /// Being sent, or queued to be: saved first on top.
    case uploading
    /// Failed, rejected, waiting for a sign-in, or unconfirmed.
    case needsAttention
    case drafts
    /// Accepted by the server and not finished there.
    case processing
    /// Finished: newest first.
    case recent
  }

  public private(set) var sections: [Section: [ImportActivityItem]] = [:]
  /// Imports that failed or were rejected, plus those that finished and the
  /// user has not seen.
  public private(set) var badgeCount = 0
  /// Per server, the imports whose files exist only on this device: what
  /// removing the server deletes.
  public private(set) var unsentCounts: [UUID: Int] = [:]

  public init() {}

  public subscript(section: Section) -> [ImportActivityItem] {
    sections[section] ?? []
  }

  /// - Parameters:
  ///   - tasks: each server's unacknowledged tasks, as far as known. Those no
  ///     import of this device started are left out.
  ///   - serversNeedingSignIn: the servers whose credential was rejected.
  ///   - progress: the uploads in flight, by import.
  public init(
    imports: [PendingImport], tasks: [UUID: [PaperlessTask]] = [:],
    serversNeedingSignIn: Set<UUID> = [],
    progress: [UUID: ImportUploadEngine.Progress] = [:], now: Date = .now
  ) {
    var sections: [Section: [ImportActivityItem]] = [:]
    let tasksByUUID = Dictionary(
      tasks.values.joined().map { ($0.taskId, $0) }, uniquingKeysWith: { first, _ in first })

    for pending in imports {
      let record = pending.record
      let task = record.taskUuid.flatMap { tasksByUUID[$0] }
      let section: Section
      var attention: ImportActivityItem.Attention?
      switch record.state {
      case .draft:
        section = .drafts
      case .queued:
        if record.errorKind == .unauthorized || serversNeedingSignIn.contains(record.serverId) {
          (section, attention) = (.needsAttention, .signIn)
        } else {
          section = .uploading
        }
      case .uploading:
        section = .uploading
      case .accepted:
        if task?.isActive != true, ImportTaskReconciler.isUnconfirmed(record, now: now) {
          (section, attention) = (.needsAttention, .unconfirmed)
        } else {
          section = .processing
        }
      case .consumed:
        section = .recent
      case .failed:
        (section, attention) = (.needsAttention, .failed)
      case .rejected:
        section = .needsAttention
        attention =
          record.errorKind == .duplicate
          ? record.duplicateOf.map { .duplicate(of: $0) } ?? .rejected : .rejected
      }
      sections[section, default: []].append(
        ImportActivityItem(
          pending: pending, task: task, progress: progress[pending.id], attention: attention))

      if PendingImportRecord.State.unsent.contains(record.state) {
        unsentCounts[record.serverId, default: 0] += 1
      }
      switch record.state {
      case .failed, .rejected: badgeCount += 1
      case .consumed where record.seenAt == nil: badgeCount += 1
      default: break
      }
    }

    self.sections = sections.mapValues { items in
      items.sorted { Self.sortDate($0) < Self.sortDate($1) }
    }
    for section in [Section.needsAttention, .recent] {
      self.sections[section]?.reverse()
    }
  }

  /// What a section is ordered by: the uploading section by when the import
  /// was saved, with those being sent ahead of those queued; the others by
  /// the stamp of the state they show.
  private static func sortDate(_ item: ImportActivityItem) -> Date {
    let record = item.pending.record
    return switch record.state {
    case .draft: record.createdAt
    case .uploading: .distantPast
    case .queued: record.queuedAt ?? record.updatedAt
    case .accepted: record.acceptedAt ?? record.updatedAt
    case .consumed, .rejected: record.finishedAt ?? record.updatedAt
    case .failed: record.updatedAt
    }
  }
}

/// Drafts that share a row of the Uploads screen: one on its own, or those
/// added together in one share or pick.
public struct ImportDraftGroup: Identifiable, Sendable, Equatable {
  public let items: [ImportActivityItem]

  public var id: UUID { items[0].pending.record.batchId ?? items[0].id }

  /// Groups `drafts` by batch. A group takes the place of its
  /// first draft, and its drafts keep their order.
  public static func groups(of drafts: [ImportActivityItem]) -> [ImportDraftGroup] {
    var order: [UUID] = []
    var groups: [UUID: [ImportActivityItem]] = [:]
    for draft in drafts {
      let key = draft.pending.record.batchId ?? draft.id
      if groups[key] == nil { order.append(key) }
      groups[key, default: []].append(draft)
    }
    return order.compactMap { groups[$0] }.map(ImportDraftGroup.init)
  }
}

/// The observable state behind the Uploads screen, its toolbar badge and the
/// remove-server confirmation.
///
/// The import rows are observed, and so are the servers' needs-auth flags and
/// the engine's progress. Server tasks are not fetched here: whoever lists
/// them passes them to ``setTasks(_:serverID:)``.
///
/// The database observation only delivers this process's writes. Call
/// ``refresh()`` when the app comes to the foreground, to pick up what the
/// Share Extension wrote.
@MainActor
@Observable
public final class ImportActivityModel {
  public private(set) var snapshot = ImportActivitySnapshot()

  public var badgeCount: Int { snapshot.badgeCount }

  @ObservationIgnored private let store: ImportStore
  @ObservationIgnored private let engine: ImportUploadEngine?
  @ObservationIgnored private let now: @Sendable () -> Date

  @ObservationIgnored private var imports: [PendingImport] = []
  @ObservationIgnored private var tasks: [UUID: [PaperlessTask]] = [:]
  @ObservationIgnored private var serversNeedingSignIn: Set<UUID> = []
  @ObservationIgnored private var observations: [Task<Void, Never>] = []
  /// Rebuilds when the next accepted import becomes unconfirmed, which
  /// happens without a write.
  @ObservationIgnored private var nextUnconfirmed: Task<Void, Never>?

  public init(
    store: ImportStore, engine: ImportUploadEngine? = nil,
    now: @escaping @Sendable () -> Date = { .now }
  ) {
    self.store = store
    self.engine = engine
    self.now = now
  }

  isolated deinit {
    for observation in observations {
      observation.cancel()
    }
    nextUnconfirmed?.cancel()
  }

  /// How many of the server's imports removing it would delete.
  public func unsentCount(serverID: UUID) -> Int {
    snapshot.unsentCounts[serverID] ?? 0
  }

  /// Begins observing. Later calls do nothing.
  public func start() {
    guard observations.isEmpty else { return }
    let database = store.database
    observations = [
      Task { [weak self] in
        do {
          for try await imports in database.observePendingImports() {
            self?.imports = imports
            self?.rebuild()
          }
        } catch {
          Logger.shared.error("Observing the pending imports failed: \(error)")
        }
      },
      Task { [weak self] in
        do {
          for try await connections in database.observeConnections() {
            self?.serversNeedingSignIn = Set(connections.filter(\.needsAuth).map(\.id))
            self?.rebuild()
          }
        } catch {
          Logger.shared.error("Observing the connections failed: \(error)")
        }
      },
    ]
    if let events = engine?.events.subscribe() {
      observations.append(
        Task { [weak self] in
          // A state change ends an upload's progress; the rows arrive through
          // the database observation.
          for await _ in events {
            self?.rebuild()
          }
        })
    }
  }

  /// Reads the imports again, for rows another process wrote. If it throws,
  /// what was known stays.
  public func refresh() async throws {
    do {
      imports = try await store.database.pendingImports()
      rebuild()
    } catch {
      Logger.shared.error("Reading the pending imports failed: \(error)")
      throw error
    }
  }

  /// Replaces what is known of a server's unacknowledged tasks.
  public func setTasks(_ tasks: [PaperlessTask], serverID: UUID) {
    self.tasks[serverID] = tasks
    rebuild()
  }

  /// Records that the user saw the finished imports, which takes them out of
  /// the badge.
  public func markSeen() async {
    do {
      try await store.database.markConsumedPendingImportsSeen(at: now())
      if observations.isEmpty { try await refresh() }
    } catch {
      Logger.shared.error("Marking the imports as seen failed: \(error)")
    }
  }

  private func rebuild() {
    let now = now()
    let rebuilt = ImportActivitySnapshot(
      imports: imports, tasks: tasks, serversNeedingSignIn: serversNeedingSignIn,
      progress: engine?.progress ?? [:], now: now)
    if rebuilt != snapshot {
      snapshot = rebuilt
    }

    nextUnconfirmed?.cancel()
    nextUnconfirmed =
      imports.map(\.record)
      .filter { $0.state == .accepted }
      .compactMap { $0.acceptedAt?.addingTimeInterval(ImportTaskReconciler.unconfirmedAfter) }
      .filter { $0 > now }.min()
      .map { date in
        Task { [weak self] in
          try? await Task.sleep(for: .seconds(date.timeIntervalSince(now)))
          guard !Task.isCancelled else { return }
          self?.rebuild()
        }
      }
  }
}
