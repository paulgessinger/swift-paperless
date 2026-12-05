//
//  TextIndexer.swift
//  Persistence
//
//  Indexes the stored texts the full-text index doesn't hold yet.
//

import Common
import Foundation
import os

/// Indexes the texts that were stored without being indexed: those from before
/// the index, and any whose row was written without its text.
///
/// One per process, like ``ContentReclaimer``. Texts stored from now on are
/// indexed as they are stored, so a pass at launch is enough.
public actor TextIndexer {
  /// What one pass did.
  public struct Report: Sendable, Equatable {
    public var indexed = 0
    /// Texts whose file could not be read. The repair walk drops a row without
    /// a file; any other is tried again by the next pass.
    public var unreadable = 0

    public init() {}
  }

  /// What one transaction indexes: few enough that the writer isn't held for
  /// long, many enough that a library goes through in a few hundred.
  enum Batch {
    static let candidates = 64
    static let characters = 2_000_000
    /// A pass that indexed this many merges the index's segments afterwards.
    static let optimizeAfter = 1_000
  }

  private let database: Database
  private let store: ContentStore?
  private var current: Task<Report, Never>?

  public init(database: Database, store: ContentStore?) {
    self.database = database
    self.store = store
  }

  /// Index every text awaiting it, or join the pass in flight.
  @discardableResult
  public func run() async -> Report {
    if let current { return await current.value }
    let task = Task { await pass() }
    current = task
    let report = await task.value
    current = nil
    return report
  }

  private func pass() async -> Report {
    var report = Report()
    guard let store else { return report }
    do {
      let awaiting = try await database.countTextsAwaitingIndex()
      guard awaiting > 0 else { return report }
      Logger.persistence.info("Text index: \(awaiting, privacy: .public) text(s) to index")

      var cursor: TextIndexCandidate?
      while true {
        try Task.checkCancellation()
        let candidates = try await database.textsAwaitingIndex(
          limit: Batch.candidates, after: cursor)
        guard let last = candidates.last else { break }
        cursor = last

        var texts: [(candidate: TextIndexCandidate, text: String)] = []
        var characters = 0
        for candidate in candidates {
          guard let text = try? store.text(for: candidate.key) else {
            report.unreadable += 1
            continue
          }
          texts.append((candidate, text))
          characters += text.utf8.count
          if characters >= Batch.characters {
            report.indexed += try await database.indexTexts(texts)
            texts.removeAll()
            characters = 0
          }
        }
        report.indexed += try await database.indexTexts(texts)
        Logger.persistence.debug(
          "Text index: \(report.indexed, privacy: .public) of \(awaiting, privacy: .public) indexed"
        )
      }
      if report.indexed >= Batch.optimizeAfter {
        try await database.optimizeTextIndex()
      }
    } catch is CancellationError {
    } catch {
      // What is left stays awaiting for the next pass.
      Logger.persistence.error("Text index: indexing stopped: \(error)")
    }
    Logger.persistence.info(
      "Text index: indexed \(report.indexed, privacy: .public), \(report.unreadable, privacy: .public) unreadable"
    )
    return report
  }
}
