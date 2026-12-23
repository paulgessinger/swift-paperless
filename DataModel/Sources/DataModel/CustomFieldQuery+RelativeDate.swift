import Foundation

extension CustomFieldQuery {
  /// A date relative to when the server runs the query, in the forms the
  /// Paperless-ngx web UI writes (Paperless-ngx 3.4+). The server parses the
  /// expression with dateparser, so it accepts more than these forms; others
  /// don't read as a `RelativeDate`.
  public struct RelativeDate: Sendable, Hashable {
    public enum Unit: String, Sendable, Hashable, CaseIterable {
      case today = "today"
      case daysAgo = "{n} days ago"
      case weeksAgo = "{n} weeks ago"
      case monthsAgo = "{n} months ago"
      case yearsAgo = "{n} years ago"
      case inDays = "in {n} days"
      case inWeeks = "in {n} weeks"
      case inMonths = "in {n} months"
      case inYears = "in {n} years"

      public var takesAmount: Bool { self != .today }
    }

    public var unit: Unit
    /// Not negative. Ignored for `.today`.
    public var amount: Int {
      didSet { amount = max(amount, 0) }
    }

    public init(_ unit: Unit, amount: Int = 0) {
      self.unit = unit
      self.amount = max(amount, 0)
    }

    /// Reads `expression` if it is in one of the forms of `Unit`.
    public init?(expression: String) {
      for unit in Unit.allCases {
        let template = unit.rawValue
        guard unit.takesAmount else {
          if expression == template {
            self.init(unit)
            return
          }
          continue
        }
        let parts = template.components(separatedBy: "{n}")
        guard expression.hasPrefix(parts[0]), expression.hasSuffix(parts[1]),
          expression.count > parts[0].count + parts[1].count
        else { continue }
        let digits = expression.dropFirst(parts[0].count).dropLast(parts[1].count)
        guard digits.wholeMatch(of: /[0-9]+/) != nil, let amount = Int(digits) else { continue }
        self.init(unit, amount: amount)
        return
      }
      return nil
    }

    /// The expression sent to the server.
    public var expression: String {
      unit.rawValue.replacingOccurrences(of: "{n}", with: "\(amount)")
    }
  }
}

extension CustomFieldQuery.Argument {
  /// The argument as a relative date, or `nil` if it isn't one. Setting it
  /// writes the expression.
  public var relativeDate: CustomFieldQuery.RelativeDate? {
    get {
      if case .string(let value) = self {
        CustomFieldQuery.RelativeDate(expression: value)
      } else {
        nil
      }
    }
    set { self = .string(newValue?.expression ?? "") }
  }
}
