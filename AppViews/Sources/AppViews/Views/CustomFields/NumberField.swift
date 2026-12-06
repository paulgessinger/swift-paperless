//
//  NumberField.swift
//  AppViews
//

import Common
import SwiftUI

/// A text field for a decimal number, where empty text is `nil`.
public struct NumberField: View {
  private let title: String
  @Binding private var value: Decimal?
  private let fractionDigits: Int

  // A binding that rejects input isn't enough: while editing, the text field
  // keeps showing what was typed. The text has to be state that changes back.
  @State private var text = ""

  @Environment(\.locale) private var locale

  public init(_ title: String, value: Binding<Decimal?>, fractionDigits: Int) {
    self.title = title
    _value = value
    self.fractionDigits = fractionDigits
  }

  private var format: DecimalInput {
    DecimalInput(locale: locale, fractionDigits: fractionDigits)
  }

  public var body: some View {
    TextField(title, text: $text)
      // The number and decimal pads have no minus key.
      .keyboardType(.numbersAndPunctuation)
      .autocorrectionDisabled()
      .onChange(of: text) { old, new in
        // Text set from the value is kept even beyond what can be typed, like
        // 1e-40, which has more digits than the input allows.
        guard new != format.text(value) else { return }
        if format.accepts(new) {
          value = format.number(new)
        } else {
          text = old
        }
      }
      // Leaves "1," alone, which stands for the same value as "1".
      .onChange(of: value, initial: true) {
        if format.number(text) != value {
          text = format.text(value)
        }
      }
  }
}
