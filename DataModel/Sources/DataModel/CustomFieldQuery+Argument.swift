import Foundation

extension CustomFieldQuery {
  /// What an operator compares a field with, which decides how it's edited.
  public enum ArgumentKind: Sendable, Hashable {
    case toggle
    case text
    case decimal
    case integer
    case date
    case option
    case options
    case documents
  }
}

extension CustomFieldQuery.FieldOperator {
  private static let comparisons: Set<Self> = [.gt, .gte, .lt, .lte]

  /// The argument this operator takes on a field of `dataType`, or `nil` if the
  /// operator isn't offered for it.
  public func argumentKind(for dataType: CustomFieldDataType) -> CustomFieldQuery.ArgumentKind? {
    if self == .exists || self == .isnull {
      return .toggle
    }
    return switch dataType {
    case .boolean: self == .exact ? .toggle : nil
    case .string, .longText, .url: [.exact, .icontains].contains(self) ? .text : nil
    case .monetary:
      [.exact, .icontains].contains(self) ? .text : Self.comparisons.contains(self) ? .decimal : nil
    case .float: self == .exact || Self.comparisons.contains(self) ? .decimal : nil
    case .integer: self == .exact || Self.comparisons.contains(self) ? .integer : nil
    case .date: [.exact, .gte, .lte].contains(self) ? .date : nil
    case .select: self == .exact ? .option : self == .in ? .options : nil
    case .documentLink: self == .contains ? .documents : nil
    case .other: nil
    }
  }
}

/// The argument read as each kind, for use in bindings. Reading a kind the
/// argument isn't gives its empty value.
extension CustomFieldQuery.Argument {
  public var isOn: Bool {
    get { if case .string(let value) = self { value != "false" } else { false } }
    set { self = .string(newValue ? "true" : "false") }
  }

  public var text: String {
    get {
      switch self {
      case .string(let value): value
      case .number(let value): "\(value)"
      case .integer(let value): "\(value)"
      case .array: ""
      }
    }
    set { self = .string(newValue) }
  }

  /// Written as an integer where it is one. Without a number, it is empty text,
  /// which the server rejects until one is typed.
  public var number: Decimal? {
    get {
      switch self {
      case .number(let value): Decimal(string: "\(value)")
      case .integer(let value): Decimal(value)
      case .string(let value):
        // `Decimal(string:)` alone reads the number at the start of "12kg".
        value.wholeMatch(of: /-?[0-9]+(\.[0-9]+)?/) != nil ? Decimal(string: value) : nil
      case .array: nil
      }
    }
    set {
      self =
        if let newValue {
          Int("\(newValue)").map { .integer($0) } ?? .number(Double("\(newValue)") ?? 0)
        } else {
          .string("")
        }
    }
  }

  public var date: Date? {
    get {
      if case .string(let value) = self {
        CustomFieldInstance.dateFormatter.date(from: value)
      } else {
        nil
      }
    }
    set { self = .string(newValue.map(CustomFieldInstance.dateFormatter.string) ?? "") }
  }

  public var strings: [String] {
    get {
      switch self {
      case .string(let value): [value]
      case .array(let values): values.compactMap { if case .string(let s) = $0 { s } else { nil } }
      default: []
      }
    }
    set { self = .array(newValue.map { .string($0) }) }
  }

  public var ids: [UInt] {
    get {
      guard case .array(let values) = self else { return [] }
      return values.compactMap { if case .integer(let id) = $0 { UInt(exactly: id) } else { nil } }
    }
    set { self = .array(newValue.map { .integer(Int($0)) }) }
  }

  /// This argument made to fit `kind`, keeping what it can. Select options must
  /// be among `options`.
  public func fitted(
    to kind: CustomFieldQuery.ArgumentKind, options: [CustomFieldSelectOption] = []
  ) -> Self {
    var result = self
    switch kind {
    case .toggle:
      result.isOn = isOn
    case .text:
      result.text = text
    case .decimal:
      if number == nil { result.number = 0 }
    case .integer:
      result.number = number.flatMap(Self.truncatedInteger) ?? 0
    case .date:
      if relativeDate == nil {
        result.date = date ?? Calendar.current.startOfDay(for: .now)
      }
    case .option:
      let id = strings.first { id in options.contains { $0.id == id } }
      result.text = id ?? options.first?.id ?? ""
    case .options:
      result.strings = strings.filter { id in options.contains { $0.id == id } }
    case .documents:
      result.ids = ids
    }
    return result
  }

  /// `value` without its fraction, or `nil` if that doesn't fit an `Int`.
  private static func truncatedInteger(_ value: Decimal) -> Decimal? {
    var value = value
    var whole = Decimal()
    NSDecimalRound(&whole, &value, 0, value < 0 ? .up : .down)
    return Int("\(whole)").map { Decimal($0) }
  }
}

extension ExprContent {
  /// This expression after `change` to its field or operator, with the argument
  /// fitted to what the result takes. An argument of the same kind is kept as
  /// is, so a date expression the app can't read survives changing the field or
  /// comparison. Select options are refitted on a field change, since they
  /// belong to their field.
  public func changing(
    fields: [UInt: CustomField], _ change: (inout ExprContent) -> Void
  ) -> ExprContent {
    var new = self
    change(&new)
    func kind(of expr: ExprContent) -> CustomFieldQuery.ArgumentKind? {
      fields[expr.id].flatMap { expr.op.argumentKind(for: $0.dataType) }
    }
    guard let field = fields[new.id], let newKind = kind(of: new) else { return new }
    let optionsOfOtherField = [.option, .options].contains(newKind) && new.id != id
    if newKind != kind(of: self) || optionsOfOtherField {
      new.arg = new.arg.fitted(to: newKind, options: field.extraData.selectOptions)
    }
    return new
  }
}
