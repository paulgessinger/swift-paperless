import Foundation

/// Converts between a decimal and the text a user types for it. Unlike
/// `Decimal(string:locale:)`, which reads the valid prefix of any text, this
/// takes the text as a whole.
public struct DecimalInput {
  private let separator: String
  private let fractionDigits: Int

  public init(locale: Locale, fractionDigits: Int) {
    separator = locale.decimalSeparator ?? "."
    self.fractionDigits = fractionDigits
  }

  /// Whether `text` is a number or the beginning of one, like "-" or "1,".
  public func accepts(_ text: String) -> Bool {
    let parts = text.trimmingPrefix("-").split(
      separator: separator, omittingEmptySubsequences: false)
    guard let integer = parts.first, parts.count <= (fractionDigits == 0 ? 1 : 2) else {
      return text.isEmpty
    }
    let fraction = parts.dropFirst().first ?? ""
    return parts.joined().allSatisfy { $0.isASCII && $0.isNumber }
      // What a `Decimal` can hold, and for integers an `Int`.
      && integer.count + fraction.count <= 38
      && (fractionDigits > 0 || integer.isEmpty || Int(text) != nil)
      && fraction.count <= fractionDigits
  }

  /// The number `text` stands for, or `nil` if there is none (yet).
  public func number(_ text: String) -> Decimal? {
    guard accepts(text), text.contains(where: \.isNumber) else { return nil }
    return Decimal(string: text.replacing(separator, with: "."))
  }

  public func text(_ number: Decimal?) -> String {
    guard let number else { return "" }
    return "\(number)".replacing(".", with: separator)
  }
}
