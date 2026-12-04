//
//  ReviewPrompt.swift
//  AppShared
//

import Common
import Foundation

/// Decides when the app may ask the system for an App Store review.
///
/// State lives in the app-group defaults, so the share extension can record
/// events; only the app presents the prompt. The system still decides whether
/// the request shows anything. Counters are best-effort across processes: two
/// processes recording at once can lose an increment.
// UserDefaults is thread-safe; it just isn't marked Sendable on every platform.
public struct ReviewPrompt: @unchecked Sendable {
  /// The gates ``shouldRequestReview()`` checks.
  public enum Threshold {
    /// Significant events since the last request (or ever, before the first).
    public static let significantEvents = 5
    /// Days since the policy first recorded anything.
    public static let daysSinceFirstSeen = 7
    /// Distinct calendar days with activity.
    public static let activeDays = 3
    /// Days since the last request.
    public static let daysSinceLastRequest = 120
  }

  /// The App Store's write-a-review page for this app. Uses `itms-apps` so it
  /// opens the App Store app rather than the in-app browser.
  public static let writeReviewURL = URL(
    string: "itms-apps://apps.apple.com/app/id6448698521?action=write-review")!

  enum Key: String, CaseIterable {
    case firstSeen = "reviewPromptFirstSeen"
    case lastActiveDay = "reviewPromptLastActiveDay"
    case activeDayCount = "reviewPromptActiveDayCount"
    case significantEventCount = "reviewPromptSignificantEventCount"
    case lastRequested = "reviewPromptLastRequested"
    case lastVersionPromptedForReview = "reviewPromptLastVersion"
  }

  private let defaults: UserDefaults
  private let now: @Sendable () -> Date
  private let appVersion: String
  private let calendar: Calendar

  public init(
    defaults: UserDefaults,
    appVersion: String,
    calendar: Calendar = .current,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.defaults = defaults
    self.appVersion = appVersion
    self.calendar = calendar
    self.now = now
  }

  /// The production policy over the app-group defaults and this bundle's version.
  public static var current: ReviewPrompt {
    ReviewPrompt(
      defaults: UserDefaults(suiteName: AppGroup.identifier) ?? .standard,
      appVersion: Bundle.main.releaseVersionNumber ?? "")
  }

  /// Records that the app was used today. Call on launch and on foreground;
  /// repeated calls on one day count once.
  public func recordActiveDay() {
    let date = now()
    if defaults.object(forKey: Key.firstSeen.rawValue) == nil {
      defaults.set(date, forKey: Key.firstSeen.rawValue)
    }
    let today = calendar.startOfDay(for: date)
    if let last = defaults.object(forKey: Key.lastActiveDay.rawValue) as? Date, last >= today {
      return
    }
    defaults.set(today, forKey: Key.lastActiveDay.rawValue)
    defaults.set(activeDayCount + 1, forKey: Key.activeDayCount.rawValue)
  }

  /// Records a successful user action, such as an upload or a saved edit.
  /// Also counts today as active.
  public func recordSignificantEvent() {
    recordActiveDay()
    defaults.set(significantEventCount + 1, forKey: Key.significantEventCount.rawValue)
  }

  /// Whether every gate in ``Threshold`` passes and this version hasn't asked yet.
  public func shouldRequestReview() -> Bool {
    let date = now()
    guard significantEventCount >= Threshold.significantEvents,
      activeDayCount >= Threshold.activeDays,
      let firstSeen = storedDate(.firstSeen),
      days(from: firstSeen, to: date) >= Threshold.daysSinceFirstSeen,
      defaults.string(forKey: Key.lastVersionPromptedForReview.rawValue) != appVersion
    else { return false }

    if let lastRequested = storedDate(.lastRequested),
      days(from: lastRequested, to: date) < Threshold.daysSinceLastRequest
    {
      return false
    }
    return true
  }

  /// Records that the app asked for a review: resets the event count and
  /// blocks this version and the next ``Threshold/daysSinceLastRequest`` days.
  public func markRequested() {
    defaults.set(now(), forKey: Key.lastRequested.rawValue)
    defaults.set(appVersion, forKey: Key.lastVersionPromptedForReview.rawValue)
    defaults.set(0, forKey: Key.significantEventCount.rawValue)
  }

  /// Removes all stored review-prompt state.
  public func reset() {
    for key in Key.allCases {
      defaults.removeObject(forKey: key.rawValue)
    }
  }

  var significantEventCount: Int {
    defaults.integer(forKey: Key.significantEventCount.rawValue)
  }

  var activeDayCount: Int {
    defaults.integer(forKey: Key.activeDayCount.rawValue)
  }

  private func storedDate(_ key: Key) -> Date? {
    defaults.object(forKey: key.rawValue) as? Date
  }

  private func days(from start: Date, to end: Date) -> Int {
    calendar.dateComponents(
      [.day], from: calendar.startOfDay(for: start), to: calendar.startOfDay(for: end)
    ).day ?? 0
  }
}
