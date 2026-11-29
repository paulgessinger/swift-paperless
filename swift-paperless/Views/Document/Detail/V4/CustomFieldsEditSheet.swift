//
//  CustomFieldsEditSheet.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 06.04.26.
//

import AppShared
import AppViews
import DataModel
import Networking
import SwiftUI

struct CustomFieldsEditSheet: View {
  @Bindable var viewModel: DocumentDetailModel

  @EnvironmentObject private var errorController: ErrorController
  @Environment(\.dismiss) private var dismiss

  @State private var document: Document
  @State private var saving = false

  private let target: UInt?
  private let initial: CustomFieldRawEntryList

  /// - Parameter target: A field to scroll to, added to the sheet if the document
  ///   doesn't have it. Only saving adds it to the document.
  init(viewModel: DocumentDetailModel, target: UInt? = nil) {
    self.viewModel = viewModel
    self.target = target
    var document = viewModel.document
    if let target, let field = viewModel.store.customFields[target],
      !document.customFields.contains(where: { $0.field == target })
    {
      document.customFields.values.append(
        CustomFieldInstance.withDefaultValue(field: field, locale: .current).rawEntry)
    }
    initial = document.customFields
    _document = State(initialValue: document)
  }

  /// The user changed something, beyond the target the sheet was opened with.
  private var isEdited: Bool {
    document.customFields != initial
  }

  private var hasChanges: Bool {
    document.customFields != viewModel.document.customFields
  }

  private func save() {
    Task {
      do {
        saving = true
        try await viewModel.updateDocument { $0.customFields = document.customFields }
        Haptics.shared.notification(.success)
        saving = false
        dismiss()
      } catch {
        saving = false
        errorController.push(mutationError: error)
      }
    }
  }

  var body: some View {
    NavigationStack {
      CustomFieldsEditView(document: $document, target: target)
        .navigationTitle(.customFields(.title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            CancelIconButton()
          }
          ToolbarItem(placement: .confirmationAction) {
            if saving {
              ProgressView()
            } else {
              SaveButton {
                save()
              }
              .disabled(!hasChanges || document.customFields.hasUnknown)
            }
          }
        }
    }
    .interactiveDismissDisabled(saving || isEdited)
  }
}
