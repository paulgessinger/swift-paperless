//
//  SelectView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 15.06.25.
//

import AppShared
import DataModel
import SwiftUI

public struct SelectView: View {
  @Binding public var instance: CustomFieldInstance

  public init(instance: Binding<CustomFieldInstance>) {
    _instance = instance
  }

  public var body: some View {
    Picker(instance.field.name, selection: $instance.value.select) {
      Text(.app(.none))
        .tag(nil as CustomField.SelectOption?)
      ForEach(instance.field.extraData.selectOptions) { option in
        Text(option.label)
          .tag(option as CustomField.SelectOption?)
      }
    }
  }
}

private let field = CustomField(
  id: 10, name: "Custom select", dataType: .select,
  extraData: .init(selectOptions: [
    .init(id: "aa", label: "Option A"),
    .init(id: "bb", label: "Option B"),
    .init(id: "cc", label: "Option C"),
  ])
)

#Preview {
  @Previewable @State var instance = CustomFieldInstance(
    field: field, value: .select(.init(id: "bb", label: "Option B"))
  )

  return Form {
    SelectView(instance: $instance)

    Section("Instance") {
      Text(String(describing: instance))
    }
  }
}
