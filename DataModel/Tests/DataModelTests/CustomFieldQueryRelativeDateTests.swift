import Foundation
import Testing

@testable import DataModel

@Suite
struct CustomFieldQueryRelativeDateTests {
  typealias RelativeDate = CustomFieldQuery.RelativeDate
  typealias Argument = CustomFieldQuery.Argument

  @Test(
    "Web UI expressions are read",
    arguments: [
      ("today", RelativeDate(.today)),
      ("30 days ago", RelativeDate(.daysAgo, amount: 30)),
      ("1 weeks ago", RelativeDate(.weeksAgo, amount: 1)),
      ("0 months ago", RelativeDate(.monthsAgo, amount: 0)),
      ("2 years ago", RelativeDate(.yearsAgo, amount: 2)),
      ("in 30 days", RelativeDate(.inDays, amount: 30)),
      ("in 3 weeks", RelativeDate(.inWeeks, amount: 3)),
      ("in 6 months", RelativeDate(.inMonths, amount: 6)),
      ("in 1 years", RelativeDate(.inYears, amount: 1)),
    ])
  func reads(expression: String, expected: RelativeDate) {
    #expect(RelativeDate(expression: expression) == expected)
    #expect(expected.expression == expression)
  }

  @Test(
    "Other values are not relative dates",
    arguments: [
      "2025-10-09", "", "Today", "days ago", " days ago", "-3 days ago", "3.5 days ago",
      "in  days", "in 3 days ago", "3 day ago", "heute", "next week",
      "99999999999999999999 days ago",
    ])
  func rejects(expression: String) {
    #expect(RelativeDate(expression: expression) == nil)
  }

  @Test func negativeAmountIsClamped() {
    #expect(RelativeDate(.daysAgo, amount: -4).expression == "0 days ago")
    var date = RelativeDate(.inDays, amount: 3)
    date.amount = -1
    #expect(date.amount == 0)
  }

  @Test func argument() {
    var argument = Argument.string("in 30 days")
    #expect(argument.relativeDate == RelativeDate(.inDays, amount: 30))
    #expect(argument.date == nil)
    argument.relativeDate = RelativeDate(.weeksAgo, amount: 2)
    #expect(argument == .string("2 weeks ago"))
    #expect(Argument.integer(3).relativeDate == nil)
  }

  @Test("Fitting to a date keeps a relative date")
  func fittingKeeps() {
    #expect(Argument.string("30 days ago").fitted(to: .date) == .string("30 days ago"))
  }

  @Test(
    "Queries with relative dates round-trip unchanged",
    arguments: [
      #"["AND",[[3,"gte","30 days ago"],[3,"lte","today"]]]"#,
      #"[3,"exact","in 2 weeks"]"#,
      #"[3,"gte","1 month ago"]"#,
    ])
  func roundTrip(raw: String) throws {
    let query = try #require(CustomFieldQuery(rawValue: raw))
    #expect(query.rawValue == raw)
  }

  static let fields: [UInt: CustomField] = [
    3: CustomField(id: 3, name: "Due", dataType: .date),
    4: CustomField(id: 4, name: "Paid", dataType: .date),
    7: CustomField(id: 7, name: "Note", dataType: .string),
  ]

  @Test(
    "Changing the field or comparison keeps a date expression",
    arguments: ["30 days ago", "1 month ago"])
  func changingKeeps(expression: String) {
    let expr = ExprContent(id: 3, op: .gte, arg: .string(expression))
    #expect(expr.changing(fields: Self.fields) { $0.op = .lte }.arg == .string(expression))
    #expect(expr.changing(fields: Self.fields) { $0.id = 4 }.arg == .string(expression))
  }

  @Test("Changing to a date from another kind gives a fixed date")
  func changingKind() throws {
    let expr = ExprContent(id: 7, op: .exact, arg: .string("1 month ago"))
    let changed = expr.changing(fields: Self.fields) { $0.id = 3 }
    let date = try #require(changed.arg.date)
    #expect(Calendar.current.isDateInToday(date))
  }

  @Test("A select option is refitted on a field change")
  func changingSelect() {
    let fields: [UInt: CustomField] = [
      1: CustomField(
        id: 1, name: "A", dataType: .select,
        extraData: .init(selectOptions: [.init(id: "a", label: "A")])),
      2: CustomField(
        id: 2, name: "B", dataType: .select,
        extraData: .init(selectOptions: [.init(id: "b", label: "B")])),
    ]
    let expr = ExprContent(id: 1, op: .exact, arg: .string("a"))
    #expect(expr.changing(fields: fields) { $0.id = 2 }.arg == .string("b"))
  }

  @Test("A saved view's relative-date rule survives filter state")
  func filterState() throws {
    let raw = #"["AND",[[3,"gte","30 days ago"],[3,"lte","today"]]]"#
    let rule = try #require(FilterRule(ruleType: .customFieldsQuery, value: .string(value: raw)))
    var state = FilterState.empty
    state.populateWith(rules: [rule])
    #expect(state.remaining.isEmpty)
    #expect(state.customField.rawValue == raw)
    #expect(state.rules(for: .tantivy) == [rule])
  }
}
