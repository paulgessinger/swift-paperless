//
//  IntegerView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 19.06.25.
//

import AppShared
import DataModel
import SwiftUI

public struct IntegerView: View {
  @Binding public var instance: CustomFieldInstance

  public init(instance: Binding<CustomFieldInstance>) {
    _instance = instance
  }

  public var body: some View {
    HStack {
      Text(instance.field.name)
        .frame(maxWidth: .infinity, alignment: .leading)

      NumberField(instance.field.name, value: $instance.value.number, fractionDigits: 0)
    }
  }
}

private let field = CustomField(id: 1, name: "Custom int", dataType: .integer)

#Preview {
  @Previewable @State var instance = CustomFieldInstance(field: field, value: .integer(123))

  return Form {
    IntegerView(instance: $instance)

    Section("Instance") {
      Text(String(describing: instance))
    }
  }
}
