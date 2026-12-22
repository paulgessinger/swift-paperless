//
//  CustomFieldsEditSheet.swift
//  AppViews
//
//  Created by Paul Gessinger on 06.04.26.
//

import AppShared
import DataModel
import Networking
import SwiftUI

public struct CustomFieldsEditSheet<Editor: DocumentFieldEditor>: View {
  @Bindable var viewModel: Editor

  @EnvironmentObject private var errorController: ErrorController
  @Environment(\.dismiss) private var dismiss

  @State private var document: Editor.Subject
  @State private var saving = false
  /// The fields the sheet opened with, the single field included. State, so that a
  /// refresh of the document while the sheet is open doesn't move it.
  @State private var initial: CustomFieldRawEntryList

  private let singleField: UInt?

  /// - Parameter singleField: The only field to show, added to the sheet if the
  ///   document doesn't have it. Only saving adds it to the document.
  public init(viewModel: Editor, singleField: UInt? = nil) {
    self.viewModel = viewModel
    self.singleField = singleField
    var document = viewModel.document
    if let singleField, let field = viewModel.store.customFields[singleField],
      !document.customFields.contains(where: { $0.field == singleField })
    {
      document.customFields.values.append(
        CustomFieldInstance.withDefaultValue(field: field, locale: .current).rawEntry)
    }
    _initial = State(initialValue: document.customFields)
    _document = State(initialValue: document)
  }

  /// The user changed something, beyond the field the sheet added,
  /// and didn't go back to what the document has.
  private var isEdited: Bool {
    document.customFields != initial && hasChanges
  }

  private var hasChanges: Bool {
    guard let singleField else {
      return document.customFields != viewModel.document.customFields
    }
    return entry(singleField, in: document) != entry(singleField, in: viewModel.document)
  }

  private func entry(_ field: UInt, in document: Editor.Subject) -> CustomFieldRawEntry? {
    document.customFields.first { $0.field == field }
  }

  /// Removes the single field from the document, if the document has it rather
  /// than the sheet adding it.
  private var removeSingleField: (() -> Void)? {
    guard let singleField,
      viewModel.document.customFields.contains(where: { $0.field == singleField })
    else { return nil }
    return {
      var customFields = document.customFields
      customFields.values.removeAll { $0.field == singleField }
      save(customFields)
    }
  }

  private func save(_ customFields: CustomFieldRawEntryList) {
    Task {
      do {
        saving = true
        try await viewModel.updateDocument {
          // Only the single field, so that a newer value of another field stays.
          if let singleField {
            $0.customFields.copyEntry(for: singleField, from: customFields)
          } else {
            $0.customFields = customFields
          }
        }
        Haptics.shared.notification(.success)
        saving = false
        dismiss()
      } catch {
        saving = false
        errorController.push(mutationError: error)
      }
    }
  }

  public var body: some View {
    NavigationStack {
      CustomFieldsEditView(document: $document, singleField: singleField)
        .disabled(saving)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            CancelIconButton()
          }
          if let removeSingleField {
            ToolbarItem(placement: .topBarTrailing) {
              Button(role: .destructive, action: removeSingleField) {
                Label(.customFields(.removeFromDocument), systemImage: "trash")
              }
              .disabled(saving)
            }
          }
          ToolbarItem(placement: .confirmationAction) {
            if saving {
              ProgressView()
            } else {
              SaveButton {
                save(document.customFields)
              }
              .disabled(!hasChanges || document.customFields.hasUnknown)
            }
          }
        }
    }
    .interactiveDismissDisabled(saving || isEdited)
  }
}
