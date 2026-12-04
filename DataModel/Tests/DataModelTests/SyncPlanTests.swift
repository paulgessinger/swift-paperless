//
//  SyncPlanTests.swift
//  DataModel
//

import Foundation
import Testing

@testable import DataModel

@Suite
struct SyncPlanTests {
  // Stable, ordered UUIDs so `sorted(by: uuidString)` is predictable in asserts.
  private static let a = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!
  private static let b = UUID(uuidString: "00000000-0000-0000-0000-0000000000BB")!
  private static let c = UUID(uuidString: "00000000-0000-0000-0000-0000000000CC")!

  private func snapshot(
    _ id: UUID, credential: CredentialState = .present,
    mode: OfflineBrowsingMode = .recentlyBrowsed,
    syncOverCellular: Bool = false
  ) -> SyncPlan.ServerSnapshot {
    .init(
      id: id, credential: credential, mode: mode,
      syncOverCellular: syncOverCellular)
  }

  private let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
  private let throttle: TimeInterval = 900

  @Test("The active server is never in the inactive action list")
  func activeExcluded() {
    let actions = SyncPlan.inactiveActions(
      connections: [snapshot(Self.a), snapshot(Self.b)],
      activeID: Self.a, lastSweep: [:], now: now, throttle: throttle,
      cost: .unrestricted)
    #expect(actions.map(\.serverID) == [Self.b])
  }

  @Test("Servers that were never swept are ordered by id")
  func stableOrdering() {
    let actions = SyncPlan.inactiveActions(
      connections: [snapshot(Self.c), snapshot(Self.a), snapshot(Self.b)],
      activeID: nil, lastSweep: [:], now: now, throttle: throttle,
      cost: .unrestricted)
    #expect(actions.map(\.serverID) == [Self.a, Self.b, Self.c])
  }

  @Test("A recently-swept credentialed server is skipped")
  func throttledSkipped() {
    let actions = SyncPlan.inactiveActions(
      connections: [snapshot(Self.a), snapshot(Self.b)],
      activeID: nil,
      lastSweep: [Self.a: now.addingTimeInterval(-(throttle - 1))],
      now: now, throttle: throttle, cost: .unrestricted)
    #expect(actions.map(\.serverID) == [Self.b])
  }

  @Test("A stale (past-throttle) credentialed server is included")
  func staleIncluded() {
    let actions = SyncPlan.inactiveActions(
      connections: [snapshot(Self.a)],
      activeID: nil,
      lastSweep: [Self.a: now.addingTimeInterval(-(throttle + 1))],
      now: now, throttle: throttle, cost: .unrestricted)
    #expect(actions.map(\.serverID) == [Self.a])
  }

  @Test("An uncredentialed server yields a needsAuthOnly action, throttle-exempt")
  func uncredentialedNeedsAuthOnly() {
    let actions = SyncPlan.inactiveActions(
      connections: [snapshot(Self.a, credential: .absent)],
      activeID: nil,
      // Even "recently swept" it must re-emit so a freshly-arrived token is caught.
      lastSweep: [Self.a: now],
      now: now, throttle: throttle, cost: .unrestricted)
    #expect(
      actions == [SyncServerAction(serverID: Self.a, needsAuthOnly: true, phases: .nothing)])
  }

  // A locked device can't read the keychain. That is not a missing token, so
  // the server must not be marked needs-auth — nor synced without a credential.
  @Test("A server whose credential can't be read is left out of the sweep")
  func unavailableCredentialSkipped() {
    let actions = SyncPlan.actions(
      connections: [snapshot(Self.a, credential: .unavailable), snapshot(Self.b)],
      scope: .all, lastSweep: [:], now: now, throttle: throttle,
      cost: .unrestricted, allowsFill: false)
    #expect(actions.map(\.serverID) == [Self.b])
  }

  @Test("Heavy fill requires both an allowed link and entireLibrary")
  func heavyFillGating() {
    func heavy(isExpensive: Bool, entire: Bool) -> Bool {
      SyncPlan.inactiveActions(
        connections: [snapshot(Self.a, mode: entire ? .entireLibrary : .recentlyBrowsed)],
        activeID: nil, lastSweep: [:], now: now, throttle: throttle,
        cost: LinkCost(isExpensive: isExpensive, isConstrained: false)
      ).first!.phases.contains(.fill)
    }
    #expect(heavy(isExpensive: false, entire: true))
    #expect(!heavy(isExpensive: false, entire: false))
    #expect(!heavy(isExpensive: true, entire: true))
    #expect(!heavy(isExpensive: true, entire: false))
  }

  @Test(
    "A server's own syncOverCellular opts it into the heavy fill on an expensive link; a sibling without the opt-in stays cheap-only in the same sweep"
  )
  func perServerCellularOptIn() {
    let actions = SyncPlan.inactiveActions(
      connections: [
        snapshot(Self.a, mode: .entireLibrary, syncOverCellular: true),
        snapshot(Self.b, mode: .entireLibrary, syncOverCellular: false),
      ],
      activeID: nil, lastSweep: [:], now: now, throttle: throttle,
      cost: LinkCost(isExpensive: true, isConstrained: false))
    #expect(actions.first(where: { $0.serverID == Self.a })?.phases.contains(.fill) == true)
    #expect(actions.first(where: { $0.serverID == Self.b })?.phases.contains(.fill) == false)
  }

  @Test("Low Data Mode blocks the heavy fill even for a server opted into cellular")
  func lowDataModeOverridesOptIn() {
    let actions = SyncPlan.inactiveActions(
      connections: [snapshot(Self.a, mode: .entireLibrary, syncOverCellular: true)],
      activeID: nil, lastSweep: [:], now: now, throttle: throttle,
      cost: LinkCost(isExpensive: true, isConstrained: true))
    #expect(actions.first?.phases.contains(.fill) == false)
  }

  @Test("Metered entireLibrary still runs the cheap tier (action present, heavy off)")
  func meteredStillSweepsCheap() {
    let actions = SyncPlan.inactiveActions(
      connections: [snapshot(Self.a, mode: .entireLibrary)],
      activeID: nil, lastSweep: [:], now: now, throttle: throttle,
      cost: LinkCost(isExpensive: true, isConstrained: false))
    #expect(actions.count == 1)
    #expect(actions.first?.needsAuthOnly == false)
    #expect(actions.first?.phases.contains(.fill) == false)
  }

  // MARK: - Scope and order

  @Test("The all scope includes the active server")
  func allIncludesActive() {
    let actions = SyncPlan.actions(
      connections: [snapshot(Self.a), snapshot(Self.b)],
      scope: .all, lastSweep: [:], now: now, throttle: throttle,
      cost: .unrestricted, allowsFill: true)
    #expect(actions.map(\.serverID) == [Self.a, Self.b])
  }

  @Test("Servers are swept stalest first, never-swept ones before all others")
  func stalestFirst() {
    let actions = SyncPlan.actions(
      connections: [snapshot(Self.a), snapshot(Self.b), snapshot(Self.c)],
      scope: .all,
      lastSweep: [
        Self.a: now.addingTimeInterval(-2 * throttle),
        Self.b: now.addingTimeInterval(-3 * throttle),
      ],
      now: now, throttle: throttle, cost: .unrestricted, allowsFill: true)
    #expect(actions.map(\.serverID) == [Self.c, Self.b, Self.a])
  }

  @Test("The throttle applies to the active server in the all scope")
  func allScopeThrottles() {
    let actions = SyncPlan.actions(
      connections: [snapshot(Self.a), snapshot(Self.b)],
      scope: .all, lastSweep: [Self.a: now], now: now, throttle: throttle,
      cost: .unrestricted, allowsFill: true)
    #expect(actions.map(\.serverID) == [Self.b])
  }

  @Test("Without allowsFill every server runs the cheap phases, even on an unmetered link")
  func noFillWhenNotAllowed() {
    let actions = SyncPlan.actions(
      connections: [snapshot(Self.a, mode: .entireLibrary), snapshot(Self.b)],
      scope: .all, lastSweep: [:], now: now, throttle: throttle,
      cost: .unrestricted, allowsFill: false)
    #expect(actions.map(\.phases) == [.cheap, .cheap])
  }

  @Test("newlyAdded returns only genuinely new, non-active ids")
  func newlyAddedDiff() {
    let added = SyncPlan.newlyAdded(
      current: [Self.a, Self.b, Self.c], known: [Self.a], activeID: Self.b)
    #expect(added == [Self.c])
  }

  @Test("A newly-added server that is the active one is not swept by the engine")
  func newlyAddedExcludesActive() {
    let added = SyncPlan.newlyAdded(current: [Self.a], known: [], activeID: Self.a)
    #expect(added.isEmpty)
  }

  // MARK: - The shared phase rule

  // `phases` is what both drivers ask: the sweep through `inactiveActions`, the
  // active server directly from the store's callers. These pin the rule itself,
  // so a change to it can't quietly apply to only one of them.

  @Test("Both gates must pass for the fill to be planned")
  func fillNeedsModeAndLink() {
    let unmetered = SyncCondition(
      cost: .unrestricted,
      syncOverCellular: false)
    let metered = SyncCondition(
      cost: LinkCost(isExpensive: true, isConstrained: false),
      syncOverCellular: false)

    #expect(SyncPlan.phases(mode: .entireLibrary, condition: unmetered) == .full)
    #expect(
      SyncPlan.phases(mode: .entireLibrary, condition: metered)
        == [.elements, .reconcile, .seed])
    // The kept documents' files need the link, not the mode.
    #expect(
      SyncPlan.phases(mode: .recentlyBrowsed, condition: unmetered)
        == [.elements, .reconcile, .seed, .keptContents, .keptFiles])
    #expect(
      SyncPlan.phases(mode: .recentlyBrowsed, condition: metered)
        == [.elements, .reconcile, .seed])
  }

  @Test("Every mode's phases, on every link, with and without the cellular opt-in")
  func phasesOfEveryMode() {
    let planned: [OfflineBrowsingMode: SyncPhases] = [
      .recentlyBrowsed: [.elements, .reconcile, .seed, .keptContents, .keptFiles],
      .libraryText: [.elements, .reconcile, .seed, .libraryContents, .details, .keptFiles],
      .entireLibrary: [.elements, .reconcile, .fill, .libraryContents, .details, .libraryFiles],
    ]
    for mode in OfflineBrowsingMode.allCases {
      for optIn in [false, true] {
        func phases(expensive: Bool, constrained: Bool) -> SyncPhases {
          SyncPlan.phases(
            mode: mode,
            condition: SyncCondition(
              cost: LinkCost(isExpensive: expensive, isConstrained: constrained),
              syncOverCellular: optIn))
        }
        #expect(phases(expensive: false, constrained: false) == planned[mode])
        #expect(
          phases(expensive: true, constrained: false)
            == (optIn ? planned[mode] : [.elements, .reconcile, .seed]))
        #expect(phases(expensive: false, constrained: true) == .cheap)
        #expect(phases(expensive: true, constrained: true) == .cheap)
      }
    }
  }

  @Test("A sweep without allowsFill fetches no texts")
  func noTextsWithoutAllowsFill() {
    let actions = SyncPlan.actions(
      connections: [snapshot(Self.a, mode: .libraryText)],
      scope: .all, lastSweep: [:], now: now, throttle: throttle,
      cost: .unrestricted, allowsFill: false)
    #expect(actions.map(\.phases) == [.cheap])
  }

  @Test("A server's own cellular opt-in reinstates the fill on a metered link")
  func cellularOptInPlansTheFill() {
    let opted = SyncCondition(
      cost: LinkCost(isExpensive: true, isConstrained: false),
      syncOverCellular: true)
    #expect(SyncPlan.phases(mode: .entireLibrary, condition: opted) == .full)
  }

  @Test("The cheap phases are never dropped, however hostile the link")
  func cheapPhasesAlwaysRun() {
    let worst = SyncCondition(
      cost: LinkCost(isExpensive: true, isConstrained: true), syncOverCellular: true
    )
    let phases = SyncPlan.phases(mode: .entireLibrary, condition: worst)
    #expect(phases.contains(.elements))
    #expect(phases.contains(.reconcile))
    #expect(!phases.contains(.fill))
  }

  @Test("The seed runs on cellular in either mode, but not in Low Data Mode or beside the fill")
  func seedFollowsLowDataModeOnly() {
    let costs = [
      LinkCost.unrestricted,
      LinkCost(isExpensive: true, isConstrained: false),
      LinkCost(isExpensive: true, isConstrained: true),
      LinkCost(isExpensive: false, isConstrained: true),
    ]
    for entire in [true, false] {
      for cost in costs {
        for optIn in [true, false] {
          let phases = SyncPlan.phases(
            mode: entire ? .entireLibrary : .recentlyBrowsed,
            condition: SyncCondition(cost: cost, syncOverCellular: optIn))
          // The fill pages the default list first, so it covers the seed.
          let covered = phases.contains(.fill)
          #expect(phases.contains(.seed) == (!cost.isConstrained && !covered))
        }
      }
    }
  }

  @Test("The sweep plans each server by the same rule the active server uses")
  func sweepAgreesWithTheSharedRule() {
    let actions = SyncPlan.inactiveActions(
      connections: [
        snapshot(Self.a, mode: .entireLibrary),
        snapshot(Self.b, mode: .entireLibrary, syncOverCellular: true),
        snapshot(Self.c, mode: .recentlyBrowsed),
      ],
      activeID: nil, lastSweep: [:], now: now, throttle: throttle,
      cost: LinkCost(isExpensive: true, isConstrained: false))

    for action in actions {
      let server = [Self.a: false, Self.b: true, Self.c: false][action.serverID]!
      let expected = SyncPlan.phases(
        mode: action.serverID != Self.c ? .entireLibrary : .recentlyBrowsed,
        condition: SyncCondition(
          cost: LinkCost(isExpensive: true, isConstrained: false),
          syncOverCellular: server))
      #expect(action.phases == expected)
    }
  }
}

@Suite("Sync phases")
struct SyncPhasesTests {
  @Test("ordered is dependency order regardless of how the set was built")
  func orderedIsCanonical() {
    #expect(
      SyncPhases(SyncPhase.allCases.reversed()).ordered == [
        .elements, .reconcile, .seed, .fill, .keptContents, .libraryContents, .details, .keptFiles,
        .libraryFiles,
      ])
    #expect(SyncPhases([.keptFiles, .elements]).ordered == [.elements, .keptFiles])
  }

  @Test("cheap omits the fill and the files, full includes both")
  func presets() {
    #expect(!SyncPhases.cheap.contains(.fill))
    #expect(SyncPhases.cheap == [.elements, .reconcile])
    #expect(SyncPhases.cheap.contains(.elements))
    #expect(SyncPhases.cheap.contains(.reconcile))
    #expect(SyncPhases.full.contains(.fill))
    #expect(SyncPhases.full.contains(.libraryContents))
    #expect(SyncPhases.full.contains(.libraryFiles))
    #expect(SyncPhases.nothing.isEmpty)
  }

  @Test(
    "the files are planned whenever the link allows proactive work; the fill needs the mode too")
  func filesFollowTheLink() {
    for entire in [true, false] {
      for cost in [LinkCost.unrestricted, LinkCost(isExpensive: true, isConstrained: false)] {
        let phases = SyncPlan.phases(
          mode: entire ? .entireLibrary : .recentlyBrowsed,
          condition: SyncCondition(cost: cost, syncOverCellular: false))
        let allowed = !cost.isExpensive
        #expect(phases.contains(.keptContents) == (allowed && !entire))
        #expect(phases.contains(.keptFiles) == (allowed && !entire))
        #expect(phases.contains(.libraryContents) == (allowed && entire))
        #expect(phases.contains(.libraryFiles) == (allowed && entire))
        #expect(phases.contains(.fill) == (entire && !cost.isExpensive))
      }
    }
  }
}
