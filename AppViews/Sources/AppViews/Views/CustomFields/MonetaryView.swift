//
//  MonetaryView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 19.06.25.
//

import AppShared
import DataModel
import SwiftUI

public struct MonetaryView: View {
  @Binding public var instance: CustomFieldInstance

  @State private var typedCurrency: String

  @Environment(\.locale) private var locale

  public init(instance: Binding<CustomFieldInstance>) {
    _instance = instance
    _typedCurrency = State(initialValue: instance.wrappedValue.value.currency)
  }

  private var defaultCurrency: String {
    instance.field.extraData.defaultCurrency ?? locale.currency?.identifier ?? ""
  }

  public var body: some View {
    VStack(alignment: .leading) {
      Text(instance.field.name)
        .font(.footnote)
        .bold()

      HStack {
        if case .monetary(let currency, let amount) = instance.value {
          Text(amount ?? 0.00, format: .currency(code: currency))
            .padding(.vertical, 4)
            .padding(.horizontal)
            .background(
              RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color("PickerBackground"))
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.default, value: instance.value)
            .contentTransition(.numericText())
        }

        TextField(defaultCurrency, text: $typedCurrency)
          .textInputAutocapitalization(.characters)
          .autocorrectionDisabled(true)
          .foregroundStyle(instance.isValid ? Color.primary : Color.red)
          .fixedSize()

        NumberField(
          String(localized: .customFields(.monetaryAmountPlaceholder)),
          value: $instance.value.number, fractionDigits: 2)
      }
    }
    .onChange(of: typedCurrency) { _, new in
      let code = String(new.uppercased().filter { ("A"..."Z").contains($0) }.prefix(3))
      typedCurrency = code
      // Empty text stands for the default currency, which is the placeholder.
      instance.value.currency = code.isEmpty ? defaultCurrency : code
    }
  }
}

private let field = CustomField(id: 1, name: "Custom monetary", dataType: .monetary)

#Preview {
  @Previewable @State var instance = CustomFieldInstance(
    field: field, value: .monetary(currency: "EUR", amount: 1234.56))
  @Previewable @State var instance2 = CustomFieldInstance(
    field: field, value: .monetary(currency: "EUR", amount: nil))

  return Form {
    MonetaryView(instance: $instance)
    MonetaryView(instance: $instance2)

    Section("Instance") {
      Text(String(describing: instance))
    }
    Section("Instance 2") {
      Text(String(describing: instance2))
    }
  }
}
