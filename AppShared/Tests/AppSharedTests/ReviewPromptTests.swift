import Foundation
import Testing

@testable import AppShared

@Suite
struct ReviewPromptTests {
  final class Clock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }

    func advance(days: Int) {
      now = now.addingTimeInterval(TimeInterval(days) * 86_400)
    }
  }

  let defaults: UserDefaults
  let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
  let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
  }()

  init() {
    let suite = "review-prompt-tests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
  }

  func policy(version: String = "1.0") -> ReviewPrompt {
    let clock = clock
    return ReviewPrompt(
      defaults: defaults, appVersion: version, calendar: calendar, now: { clock.now })
  }

  /// Satisfies every gate: three active days over the first-seen window and
  /// enough events.
  func makeEligible(_ policy: ReviewPrompt) {
    policy.recordActiveDay()
    clock.advance(days: 3)
    policy.recordActiveDay()
    clock.advance(days: 4)
    for _ in 0..<ReviewPrompt.Threshold.significantEvents {
      policy.recordSignificantEvent()
    }
  }

  @Test("Asks once every gate passes")
  func eligible() {
    let policy = policy()
    makeEligible(policy)
    #expect(policy.activeDayCount == 3)
    #expect(policy.shouldRequestReview())
  }

  @Test("A fresh install doesn't ask")
  func fresh() {
    #expect(!policy().shouldRequestReview())
  }

  @Test("Needs enough significant events")
  func eventGate() {
    let policy = policy()
    makeEligible(policy)
    defaults.set(
      ReviewPrompt.Threshold.significantEvents - 1,
      forKey: ReviewPrompt.Key.significantEventCount.rawValue)
    #expect(!policy.shouldRequestReview())
    policy.recordSignificantEvent()
    #expect(policy.shouldRequestReview())
  }

  @Test("Needs the first-seen date far enough back")
  func firstSeenGate() {
    let policy = policy()
    policy.recordActiveDay()
    clock.advance(days: 1)
    policy.recordActiveDay()
    clock.advance(days: ReviewPrompt.Threshold.daysSinceFirstSeen - 2)
    for _ in 0..<ReviewPrompt.Threshold.significantEvents {
      policy.recordSignificantEvent()
    }
    #expect(policy.activeDayCount == 3)
    #expect(!policy.shouldRequestReview())
    clock.advance(days: 1)
    #expect(policy.shouldRequestReview())
  }

  @Test("Needs enough distinct active days; repeats on one day count once")
  func activeDayGate() {
    let policy = policy()
    policy.recordActiveDay()
    clock.advance(days: ReviewPrompt.Threshold.daysSinceFirstSeen)
    for _ in 0..<ReviewPrompt.Threshold.significantEvents {
      policy.recordSignificantEvent()
    }
    policy.recordActiveDay()
    #expect(policy.activeDayCount == 2)
    #expect(!policy.shouldRequestReview())
    clock.advance(days: 1)
    policy.recordActiveDay()
    #expect(policy.shouldRequestReview())
  }

  @Test("A significant event records the first-seen date and the active day")
  func eventRecordsActivity() {
    let policy = policy()
    policy.recordSignificantEvent()
    #expect(defaults.object(forKey: ReviewPrompt.Key.firstSeen.rawValue) as? Date == clock.now)
    #expect(policy.activeDayCount == 1)
    #expect(policy.significantEventCount == 1)
  }

  @Test("Asks at most once per app version")
  func versionGate() {
    let policy = policy(version: "1.0")
    makeEligible(policy)
    policy.markRequested()
    #expect(policy.significantEventCount == 0)

    clock.advance(days: ReviewPrompt.Threshold.daysSinceLastRequest)
    for _ in 0..<ReviewPrompt.Threshold.significantEvents {
      policy.recordSignificantEvent()
    }
    #expect(!policy.shouldRequestReview())
    #expect(self.policy(version: "1.1").shouldRequestReview())
  }

  @Test("Waits long enough after the last request, even on a new version")
  func intervalGate() {
    let policy = policy(version: "1.0")
    makeEligible(policy)
    policy.markRequested()

    let next = self.policy(version: "1.1")
    clock.advance(days: ReviewPrompt.Threshold.daysSinceLastRequest - 1)
    for _ in 0..<ReviewPrompt.Threshold.significantEvents {
      next.recordSignificantEvent()
    }
    #expect(!next.shouldRequestReview())
    clock.advance(days: 1)
    #expect(next.shouldRequestReview())
  }

  @Test("Reset clears all state")
  func reset() {
    let policy = policy()
    makeEligible(policy)
    policy.markRequested()
    policy.reset()
    for key in ReviewPrompt.Key.allCases {
      #expect(defaults.object(forKey: key.rawValue) == nil)
    }
  }
}
