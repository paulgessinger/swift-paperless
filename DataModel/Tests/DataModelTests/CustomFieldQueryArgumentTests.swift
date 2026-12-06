import Foundation
import Testing

@testable import DataModel

@Suite
struct CustomFieldQueryArgumentTests {
  typealias Argument = CustomFieldQuery.Argument
  typealias Kind = CustomFieldQuery.ArgumentKind

  static let options: [CustomFieldSelectOption] = [
    .init(id: "b1", label: "B1"), .init(id: "b2", label: "B2"),
  ]

  @Test(
    "Operators offered per data type",
    arguments: [
      (CustomFieldDataType.boolean, [Kind.toggle, .toggle, .toggle]),
      (.string, [.toggle, .toggle, .text]),
      (.float, [.toggle, .toggle, .decimal]),
      (.select, [.toggle, .toggle, .option]),
      (.other("x"), [.toggle, .toggle, nil]),
    ] as [(CustomFieldDataType, [Kind?])])
  func kinds(dataType: CustomFieldDataType, expected: [Kind?]) {
    let ops: [CustomFieldQuery.FieldOperator] = [.exists, .isnull, .exact]
    #expect(ops.map { $0.argumentKind(for: dataType) } == expected)
  }

  @Test func comparisons() {
    #expect(CustomFieldQuery.FieldOperator.gt.argumentKind(for: .monetary) == .decimal)
    #expect(CustomFieldQuery.FieldOperator.gt.argumentKind(for: .integer) == .integer)
    #expect(CustomFieldQuery.FieldOperator.gt.argumentKind(for: .date) == nil)
    #expect(CustomFieldQuery.FieldOperator.gte.argumentKind(for: .date) == .date)
    #expect(CustomFieldQuery.FieldOperator.in.argumentKind(for: .select) == .options)
    #expect(CustomFieldQuery.FieldOperator.contains.argumentKind(for: .documentLink) == .documents)
    #expect(CustomFieldQuery.FieldOperator.contains.argumentKind(for: .string) == nil)
  }

  @Test(
    "An argument that fits is kept",
    arguments: [
      (Argument.integer(6), Kind.decimal),
      (.number(6.5), .decimal),
      (.string("6.5"), .decimal),
      (.integer(6), .integer),
      (.string("true"), .toggle),
      (.string("x"), .text),
      (.string("2025-10-09"), .date),
      (.string("b2"), .option),
      (.array([.string("b2")]), .options),
      (.array([.integer(3), .integer(1)]), .documents),
    ] as [(Argument, Kind)])
  func fittingKeeps(argument: Argument, kind: Kind) {
    #expect(argument.fitted(to: kind, options: Self.options) == argument)
  }

  @Test(
    "An argument that doesn't fit is replaced",
    arguments: [
      (Argument.string("a2"), Kind.option, Argument.string("b1")),
      (.array([.string("a1"), .string("b2")]), .options, .array([.string("b2")])),
      (.string("x"), .decimal, .integer(0)),
      (.number(6.5), .integer, .integer(6)),
      (.number(-6.5), .integer, .integer(-6)),
      (.string("9223372036854775808"), .integer, .integer(0)),
      (.string("12kg"), .decimal, .integer(0)),
      (.integer(6), .text, .string("6")),
      (.string("x"), .toggle, .string("true")),
      (.array([.integer(1), .string("x")]), .documents, .array([.integer(1)])),
    ] as [(Argument, Kind, Argument)])
  func fittingReplaces(argument: Argument, kind: Kind, expected: Argument) {
    #expect(argument.fitted(to: kind, options: Self.options) == expected)
  }

  @Test func invalidDateBecomesToday() throws {
    let fitted = Argument.string("x").fitted(to: .date)
    let date = try #require(fitted.date)
    #expect(Calendar.current.isDateInToday(date))
  }

  @Test func number() {
    var argument = Argument.string("")
    argument.number = Decimal(string: "6.5")
    #expect(argument == .number(6.5))
    argument.number = 6
    #expect(argument == .integer(6))
    argument.number = nil
    #expect(argument == .string(""))
  }

  @Test("A whole-number float keeps its encoding")
  func wholeNumberEncoding() throws {
    let query = try #require(CustomFieldQuery(rawValue: #"[1,"gt",6]"#))
    guard case .expr(var expr) = query else {
      Issue.record("not an expression")
      return
    }
    expr.arg = expr.arg.fitted(to: .decimal)
    #expect(CustomFieldQuery.expr(expr).rawValue == #"[1,"gt",6]"#)
  }
}
