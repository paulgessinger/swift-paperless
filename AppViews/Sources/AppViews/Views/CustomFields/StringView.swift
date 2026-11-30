//
//  StringView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 19.06.25.
//

import AppShared
import DataModel
import SwiftUI

public struct StringView: View {
  @Binding public var instance: CustomFieldInstance

  public init(instance: Binding<CustomFieldInstance>) {
    _instance = instance
  }

  public var body: some View {
    let isEmpty = instance.value.string.isEmpty

    VStack(alignment: .leading) {
      if !isEmpty {
        Text(instance.field.name)
          .font(.footnote)
          .bold()
          .transition(.opacity.combined(with: .move(edge: .bottom)))
      }

      TextField(instance.field.name, text: $instance.value.string)
    }
    .animation(.spring(), value: isEmpty)
  }
}

private let field = CustomField(id: 1, name: "Custom string", dataType: .string)

#Preview {
  @Previewable @State var instance = CustomFieldInstance(field: field, value: .string(""))

  return Form {
    StringView(instance: $instance)

    Section("Instance") {
      Text(String(describing: instance))
    }
  }
}
