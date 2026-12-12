import DataModel
import Foundation

extension CustomFieldQuery.FieldOperator {
  public var localizedName: String {
    switch self {
    case .exists: String(localized: .customFields(.queryExists))
    case .isnull: String(localized: .customFields(.queryIsNull))
    case .exact: String(localized: .customFields(.queryExact))
    case .gt: String(localized: .customFields(.queryGreaterThan))
    case .gte: String(localized: .customFields(.queryGreaterThanOrEqual))
    case .lt: String(localized: .customFields(.queryLessThan))
    case .lte: String(localized: .customFields(.queryLessThanOrEqual))
    case .in: String(localized: .customFields(.queryIn))
    case .contains: String(localized: .customFields(.queryContains))
    case .icontains: String(localized: .customFields(.queryContainsCaseInsensitive))
    }
  }

  public var shortDisplay: String {
    switch self {
    case .exact: "="
    case .gt: ">"
    case .gte: "≥"
    case .lt: "<"
    case .lte: "≤"
    default: localizedName
    }
  }
}

extension CustomFieldQuery.LogicalOperator {
  public var localizedName: String {
    switch self {
    case .and: String(localized: .customFields(.queryAnd))
    case .or: String(localized: .customFields(.queryOr))
    }
  }
}

extension CustomFieldQuery.RelativeDate {
  /// The date as a phrase, e.g. "in 2 weeks" or "today". A zero amount is the
  /// same day, so it reads as today.
  public func localizedDescription(
    locale: Locale = .current, context: Formatter.Context = .unknown
  ) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = locale
    formatter.unitsStyle = .full
    formatter.formattingContext = context
    guard unit.takesAmount, amount > 0 else {
      formatter.dateTimeStyle = .named
      return formatter.localizedString(from: DateComponents(day: 0))
    }
    formatter.dateTimeStyle = .numeric
    let signed = [.daysAgo, .weeksAgo, .monthsAgo, .yearsAgo].contains(unit) ? -amount : amount
    let components =
      switch unit {
      case .daysAgo, .inDays: DateComponents(day: signed)
      case .weeksAgo, .inWeeks: DateComponents(weekOfMonth: signed)
      case .monthsAgo, .inMonths: DateComponents(month: signed)
      case .today, .yearsAgo, .inYears: DateComponents(year: signed)
      }
    return formatter.localizedString(from: components)
  }

  /// The label of `unit` in a unit picker, at this date's amount. A zero amount
  /// is labelled as 1, so the past and future units stay apart.
  public func unitLabel(_ unit: Unit, locale: Locale = .current) -> String {
    Self(unit, amount: max(amount, 1)).localizedDescription(
      locale: locale, context: .beginningOfSentence)
  }
}
