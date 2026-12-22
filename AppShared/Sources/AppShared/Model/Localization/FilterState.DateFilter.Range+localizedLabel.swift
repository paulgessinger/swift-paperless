//
//  FilterState.DateFilter.Range+localizedLabel.swift
//  AppShared
//

import DataModel

extension FilterState.DateFilter.Range {
  public var localizedLabel: String {
    switch self {
    case .currentYear: String(localized: .app(.dateFilterCurrentYear))
    case .currentMonth: String(localized: .app(.dateFilterCurrentMonth))
    case .today: String(localized: .app(.dateFilterToday))
    case .yesterday: String(localized: .app(.dateFilterYesterday))
    case .previousWeek: String(localized: .app(.dateFilterPreviousWeek))
    case .previousMonth: String(localized: .app(.dateFilterPreviousMonth))
    case .previousQuarter: String(localized: .app(.dateFilterPreviousQuarter))
    case .previousYear: String(localized: .app(.dateFilterPreviousYear))

    case .within(let num, let interval):
      switch interval {
      case .week: String(localized: .app(.dateFilterWithinWeeks(num.magnitude)))
      case .month: String(localized: .app(.dateFilterWithinMonths(num.magnitude)))
      case .year: String(localized: .app(.dateFilterWithinYears(num.magnitude)))
      }
    }
  }
}
