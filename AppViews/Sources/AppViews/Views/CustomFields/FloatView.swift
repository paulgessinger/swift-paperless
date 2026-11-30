//
//  FloatView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 18.06.25.
//

import AppShared
import DataModel
import SwiftUI

public struct FloatView: View {
  @Binding public var instance: CustomFieldInstance

  public init(instance: Binding<CustomFieldInstance>) {
    _instance = instance
  }

  public var body: some View {
    HStack {
      Text(instance.field.name)
        .frame(maxWidth: .infinity, alignment: .leading)

      NumberField(instance.field.name, value: $instance.value.number, fractionDigits: 38)
    }
  }
}

private let field = CustomField(id: 1, name: "Custom float", dataType: .float)

#Preview {
  @Previewable @State var instance = CustomFieldInstance(field: field, value: .float(123.45))

  return Form {
    FloatView(instance: $instance)

    Section("Instance") {
      Text(String(describing: instance))
    }
  }
}
