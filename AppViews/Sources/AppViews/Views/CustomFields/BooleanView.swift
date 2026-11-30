//
//  BooleanView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 19.06.25.
//

import AppShared
import DataModel
import SwiftUI

public struct BooleanView: View {
  @Binding public var instance: CustomFieldInstance

  public init(instance: Binding<CustomFieldInstance>) {
    _instance = instance
  }

  public var body: some View {
    Toggle(isOn: $instance.value.boolean) {
      Text(instance.field.name)
    }
  }
}

private let field = CustomField(id: 1, name: "Custom bool", dataType: .boolean)

#Preview {
  @Previewable @State var instance = CustomFieldInstance(field: field, value: .boolean(true))

  return Form {
    BooleanView(instance: $instance)

    Section("Instance") {
      Text(String(describing: instance))
    }
  }
}
