//
//  DateView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 18.06.25.
//

import AppShared
import DataModel
import SwiftUI

public struct DateView: View {
  @Binding public var instance: CustomFieldInstance

  public init(instance: Binding<CustomFieldInstance>) {
    _instance = instance
  }

  private var value: Date? { instance.value.date }

  private func set(_ date: Date) {
    instance.value.date = Calendar.current.startOfDay(for: date)
  }

  public var body: some View {
    VStack {
      HStack {
        VStack(alignment: .leading) {
          Text(instance.field.name)
            .frame(maxWidth: .infinity, alignment: .leading)
          if value == nil {
            Text(.customFields(.noDateDescription))
              .font(.caption)
          }
        }

        if let value {
          DatePicker(
            selection: Binding(get: { value }, set: { set($0) }), displayedComponents: .date
          ) {
            Image(systemName: "xmark.circle.fill")
              .foregroundColor(.secondary)
              .accessibilityLabel(String(localized: .customFields(.dateClear)))
              .contentShape(Rectangle())
              .onTapGesture {
                instance.value.date = nil
              }
          }
        } else {
          HStack {
            Image(systemName: "plus.circle.fill")
            Text(.customFields(.dateAdd))
          }
          .foregroundColor(.accentColor)
          .onTapGesture {
            set(.now)
          }
        }
      }
    }
    .animation(.spring, value: value == nil)
  }
}

private let field = CustomField(id: 1, name: "Custom date", dataType: .date)

#Preview {
  @Previewable @State var instance = CustomFieldInstance(field: field, value: .date(.now))

  return Form {
    DateView(instance: $instance)

    Section("Instance") {
      Text(String(describing: instance))
      Text(String(describing: instance.value.rawValue))
    }
  }
}
