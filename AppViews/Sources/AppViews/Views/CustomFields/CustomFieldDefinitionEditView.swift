//
//  CustomFieldDefinitionEditView.swift
//  AppViews
//

import AppShared
import DataModel
import Networking
import SwiftUI
import os

/// The form behind both creating a custom field and editing one.
private struct CustomFieldDefinitionForm<Element: CustomFieldProtocol, TypeRow: View>: View {
  /// An option under edit. New options have no server id yet, so rows need one of
  /// their own.
  private struct Option: Identifiable {
    let id = UUID()
    var option: CustomFieldSelectOption
  }

  @State private var field: Element
  @State private var options: [Option]
  @State private var currency: String
  @FocusState private var focusedOption: UUID?

  private let saveLabel: String
  private let onSave: ((Element) throws -> Void)?
  private let typeRow: (Binding<Element>) -> TypeRow

  init(
    field: Element, saveLabel: String, onSave: ((Element) throws -> Void)?,
    @ViewBuilder typeRow: @escaping (Binding<Element>) -> TypeRow
  ) {
    _field = State(initialValue: field)
    _options = State(initialValue: field.extraData.selectOptions.map { Option(option: $0) })
    _currency = State(initialValue: field.extraData.defaultCurrency ?? "")
    self.saveLabel = saveLabel
    self.onSave = onSave
    self.typeRow = typeRow
  }

  /// What would be saved.
  private var result: Element {
    var result = field
    result.name = field.name.trimmingCharacters(in: .whitespaces)
    result.extraData.selectOptions = options.map {
      var option = $0.option
      option.label = option.label.trimmingCharacters(in: .whitespaces)
      return option
    }
    // Here rather than in the text field: rewriting the text while the user types
    // can drop characters.
    let currency = currency.trimmingCharacters(in: .whitespaces).uppercased()
    result.extraData.defaultCurrency = currency.isEmpty ? nil : currency
    return result
  }

  /// The field has options the app couldn't read, which saving would delete.
  private var isLocked: Bool { !field.isEditable }

  private func addOption() {
    let option = Option(option: .init(id: "", label: ""))
    options.append(option)
    focusedOption = option.id
  }

  var body: some View {
    Form {
      Section {
        TextField(String(localized: .customFields(.fieldName)), text: $field.name)
          .clearable($field.name)
          .disabled(isLocked)
        typeRow($field)
      } header: {
        Text(.app(.properties))
      } footer: {
        if Element.self == ProtoCustomField.self {
          Text(.customFields(.fieldTypeFooter))
        }
      }

      if field.dataType == .monetary {
        Section {
          TextField(String(localized: .customFields(.fieldCurrencyPlaceholder)), text: $currency)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
        } header: {
          Text(.customFields(.fieldCurrencyHeader))
        } footer: {
          Text(.customFields(.fieldCurrencyFooter))
        }
      }

      if field.dataType == .select {
        Section {
          ForEach($options) { $option in
            TextField(
              String(localized: .customFields(.fieldOptionPlaceholder)),
              text: $option.option.label
            )
            .focused($focusedOption, equals: option.id)
            .submitLabel(.done)
            .disabled(isLocked)
          }
          .onDelete { options.remove(atOffsets: $0) }
          .deleteDisabled(isLocked)

          if !isLocked {
            Button {
              withAnimation { addOption() }
            } label: {
              Label(String(localized: .customFields(.fieldOptionAdd)), systemImage: "plus")
            }
          }
        } header: {
          Text(.customFields(.fieldOptionsHeader))
        } footer: {
          if isLocked {
            Text(.customFields(.fieldOptionsUnreadableFooter))
          } else {
            Text(.customFields(.fieldOptionsFooter))
          }
        }
      }
    }
    .animation(.default, value: field.dataType)

    .toolbar {
      ToolbarItem(placement: .navigationBarTrailing) {
        SaveButton(saveLabel) {
          do {
            try onSave?(result)
          } catch {
            Logger.shared.error("Save custom field error: \(error)")
          }
        }
        .disabled(isLocked || !result.isValid)
        .bold()
      }
    }
  }
}

public struct CustomFieldDefinitionEditView: EditViewProtocol {
  private let field: CustomField
  private let onSave: ((CustomField) throws -> Void)?

  public init(element: CustomField, onSave: ((CustomField) throws -> Void)?) {
    field = element
    self.onSave = onSave
  }

  public var body: some View {
    CustomFieldDefinitionForm(
      field: field, saveLabel: String(localized: .app(.save)), onSave: onSave
    ) { _ in
      LabeledContent(
        String(localized: .customFields(.fieldType)), value: field.dataType.localizedName)
    }
  }
}

public struct CustomFieldDefinitionCreateView: CreateViewProtocol {
  @Environment(DocumentStore.self) private var store

  private let onSave: (ProtoCustomField) throws -> Void

  public init(onSave: @escaping (ProtoCustomField) throws -> Void) {
    self.onSave = onSave
  }

  private var dataTypes: [CustomFieldDataType] {
    let longText: [CustomFieldDataType] =
      store.repository.supports(feature: .customFieldLongText) ? [.longText] : []
    return [.string] + longText
      + [.url, .date, .boolean, .integer, .float, .monetary, .documentLink, .select]
  }

  public var body: some View {
    CustomFieldDefinitionForm(
      field: ProtoCustomField(), saveLabel: String(localized: .app(.add)), onSave: onSave
    ) { $field in
      Picker(String(localized: .customFields(.fieldType)), selection: $field.dataType) {
        ForEach(dataTypes, id: \.self) {
          Text($0.localizedName).tag($0)
        }
      }
    }
  }
}

#Preview("Create") {
  @Previewable @State var store = DocumentStore.preview()

  NavigationStack {
    CustomFieldDefinitionCreateView(onSave: { _ in })
      .navigationBarTitleDisplayMode(.inline)
  }
  .environment(store)
}

#Preview("Edit select") {
  NavigationStack {
    CustomFieldDefinitionEditView(
      element: CustomField(
        id: 1, name: "Status", dataType: .select,
        extraData: .init(selectOptions: [
          .init(id: "a", label: "Open"), .init(id: "b", label: "Done"),
        ])),
      onSave: { _ in }
    )
    .navigationBarTitleDisplayMode(.inline)
  }
}

#Preview("Edit select with unreadable options") {
  NavigationStack {
    CustomFieldDefinitionEditView(
      element: CustomField(
        id: 1, name: "Status", dataType: .select,
        extraData: .init(
          selectOptions: [.init(id: "a", label: "Open")], hasUnreadableSelectOptions: true)),
      onSave: { _ in }
    )
    .navigationBarTitleDisplayMode(.inline)
  }
}
