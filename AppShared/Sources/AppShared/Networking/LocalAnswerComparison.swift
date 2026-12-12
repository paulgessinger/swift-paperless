import DataModel
import Foundation
import Persistence
import os

/// Compares a filter's answer from the cached rows with the server's, as a
/// fill pages the server's in, and logs how they differ.
///
/// The local answer is computed before the fill's first write, because the
/// fill updates the rows it returns and would hide a difference that came from
/// a stale row. Only the id sets are compared, not the order.
struct LocalAnswerComparison: Sendable {
  /// Why the server lists a document the local answer lacks.
  enum Cause: String, Sendable, CaseIterable {
    /// No row was cached for it.
    case noRow
    /// The cached row had another `modified` than the server's copy.
    case staleRow
    /// The cached row was current by `modified`, so the rule evaluation or a
    /// change the server made without moving `modified` differs.
    case unexplained
  }

  struct Summary: Sendable, Equatable {
    var filters: [String] = []
    var serverCount = 0
    var localCount = 0
    var serverOnly: [Cause: Int] = [:]
    /// Documents only the local answer has. A fill can't tell why: the server
    /// did not return them, so their current `modified` is unknown.
    var localOnly = 0

    var matches: Bool { serverOnly.isEmpty && localOnly == 0 }
  }

  private let filters: [String]
  private let local: [UInt: Date?]
  private var seen: Set<UInt> = []
  private var serverOnly: [Cause: Int] = [:]

  init(answer: LocalQueryAnswer) {
    filters = answer.filters
    local = Dictionary(
      answer.matches.map { ($0.id, $0.modified) }, uniquingKeysWith: { first, _ in first })
  }

  /// The documents of a page that need their cached `modified` looked up
  /// before the page is written: those the local answer lacks.
  func unmatched(in page: [Document]) -> [UInt] {
    page.map(\.id).filter { local[$0] == nil && !seen.contains($0) }
  }

  /// Record a page of the server's answer. `cachedModified` holds the cached
  /// rows' `modified` for ``unmatched(in:)``, read before the page is written;
  /// an id without an entry has no row.
  mutating func note(page: [Document], cachedModified: [UInt: Date?]) {
    for document in page where seen.insert(document.id).inserted {
      guard local[document.id] == nil else { continue }
      let cause: Cause =
        if let cached = cachedModified[document.id] {
          cached == document.modified ? .unexplained : .staleRow
        } else {
          .noRow
        }
      serverOnly[cause, default: 0] += 1
    }
  }

  /// The comparison once the fill has paged the whole answer.
  var summary: Summary {
    Summary(
      filters: filters, serverCount: seen.count, localCount: local.count,
      serverOnly: serverOnly, localOnly: local.keys.filter { !seen.contains($0) }.count)
  }
}

extension LocalAnswerComparison.Summary {
  /// Parameter names and counts only: no values, ids or search text.
  func log() {
    guard !matches else {
      Logger.localQuery.debug(
        "Local answer matches the server's: \(serverCount, privacy: .public) documents")
      return
    }
    let causes = LocalAnswerComparison.Cause.allCases
      .map { "\($0.rawValue)=\(serverOnly[$0] ?? 0)" }.joined(separator: " ")
    Logger.localQuery.notice(
      """
      Local answer differs from the server's: \
      filters=\(filters.joined(separator: ","), privacy: .public) \
      server=\(serverCount, privacy: .public) local=\(localCount, privacy: .public) \
      serverOnly(\(causes, privacy: .public)) localOnly=\(localOnly, privacy: .public)
      """)
  }
}
