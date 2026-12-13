import DataModel
import Foundation
import Persistence
import os

/// Compares a filter's answer from the cached rows with the server's, as a
/// fill pages the server's in, and logs how they differ.
///
/// Both the local answer and the cached rows a difference is explained with
/// come from one read before the fill's first write: the fill, or another one
/// running beside it, updates those rows and would hide a difference that came
/// from a missing or stale row. Only the id sets are compared, not the order.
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
  /// `modified` of the cached documents the local answer lacks.
  private let others: [UInt: Date?]
  private var seen: Set<UInt> = []
  private var serverOnly: [Cause: Int] = [:]

  init(answer: LocalQueryAnswer) {
    filters = answer.filters
    local = Dictionary(
      answer.matches.map { ($0.id, $0.modified) }, uniquingKeysWith: { first, _ in first })
    others = Dictionary(
      answer.others.map { ($0.id, $0.modified) }, uniquingKeysWith: { first, _ in first })
  }

  /// Compare one page of the server's answer with the local answer. Keeps, in
  /// memory only, the ids the server has returned so far and a count per
  /// cause of the ones the local answer lacks; ``summary`` reads both.
  mutating func compare(serverPage page: [Document]) {
    for document in page where seen.insert(document.id).inserted {
      guard local[document.id] == nil else { continue }
      let cause: Cause =
        if let cached = others[document.id] {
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
