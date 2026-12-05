import Common
import Foundation
import Testing

@Suite
struct DecimalInputTests {
  private let us = DecimalInput(locale: Locale(identifier: "en_US"), fractionDigits: 2)
  private let german = DecimalInput(locale: Locale(identifier: "de_DE"), fractionDigits: 2)
  private let integer = DecimalInput(locale: Locale(identifier: "en_US"), fractionDigits: 0)

  @Test(arguments: ["", "-", "1", "-1", "1.", "1.5", ".5", "-.5", "1.50", "007"])
  func accepted(text: String) {
    #expect(us.accepts(text))
  }

  @Test(arguments: ["a", "1a", "1,5", "1.2.3", "--1", "1-", "1.555", "1e5", "inf", "٣", " 1"])
  func rejected(text: String) {
    #expect(!us.accepts(text))
    #expect(us.number(text) == nil)
  }

  @Test func separatorFollowsLocale() {
    #expect(german.number("1,5") == Decimal(string: "1.5"))
    #expect(!german.accepts("1.5"))
    #expect(german.text(Decimal(string: "-1.5")) == "-1,5")
  }

  @Test(arguments: ["", "-", ".", "-."])
  func incompleteTextIsNoNumber(text: String) {
    #expect(us.accepts(text))
    #expect(us.number(text) == nil)
  }

  @Test func integers() {
    #expect(!integer.accepts("1."))
    #expect(integer.number("-12") == -12)
    #expect(integer.accepts("9223372036854775807"))
    #expect(integer.accepts("-9223372036854775808"))
    #expect(!integer.accepts("9223372036854775808"))
  }

  @Test func textHasNoExponent() throws {
    let large = try #require(Decimal(string: "1e+20"))
    #expect(us.text(large) == "100000000000000000000")
    #expect(us.accepts(us.text(large)))
  }
}
