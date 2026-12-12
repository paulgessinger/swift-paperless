import DataModel
import Foundation
import Testing

@testable import AppShared

@Suite
struct RelativeDateDescriptionTests {
  typealias RelativeDate = CustomFieldQuery.RelativeDate

  @Test(
    arguments: [
      (RelativeDate(.today), "today"),
      (RelativeDate(.daysAgo, amount: 30), "30 days ago"),
      (RelativeDate(.weeksAgo, amount: 1), "1 week ago"),
      (RelativeDate(.inWeeks, amount: 2), "in 2 weeks"),
      (RelativeDate(.inMonths, amount: 6), "in 6 months"),
      (RelativeDate(.yearsAgo, amount: 2), "2 years ago"),
      (RelativeDate(.daysAgo, amount: 0), "today"),
      (RelativeDate(.inMonths, amount: 0), "today"),
    ])
  func english(date: RelativeDate, expected: String) {
    #expect(date.localizedDescription(locale: Locale(identifier: "en_US")) == expected)
  }

  @Test func otherLanguages() {
    #expect(
      RelativeDate(.daysAgo, amount: 30).localizedDescription(locale: Locale(identifier: "de_DE"))
        == "vor 30 Tagen")
    #expect(
      RelativeDate(.weeksAgo, amount: 2).localizedDescription(locale: Locale(identifier: "pl_PL"))
        == "2 tygodnie temu")
  }

  @Test("Unit labels use the amount, and 1 for zero")
  func unitLabels() {
    let en = Locale(identifier: "en_US")
    #expect(RelativeDate(.daysAgo, amount: 30).unitLabel(.inWeeks, locale: en) == "In 30 weeks")
    #expect(RelativeDate(.daysAgo, amount: 0).unitLabel(.monthsAgo, locale: en) == "1 month ago")
    #expect(RelativeDate(.daysAgo, amount: 5).unitLabel(.today, locale: en) == "Today")
  }
}
