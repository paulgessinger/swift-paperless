//
//  OwnerEditSheet.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 04.04.26.
//

import AppShared
import AppViews
import DataModel
import Networking
import SwiftUI
import os

struct OwnerEditSheet: View {
  @Bindable var viewModel: DocumentDetailModel

  @Environment(DocumentStore.self) private var store
  @EnvironmentObject private var errorController: ErrorController
  @Environment(\.dismiss) private var dismiss

  @State private var document: Document
  @State private var saving = false

  init(viewModel: DocumentDetailModel) {
    self.viewModel = viewModel
    _document = State(initialValue: viewModel.document)
  }

  private var hasChanges: Bool {
    document.owner != viewModel.document.owner
      || document.permissions != viewModel.document.permissions
  }

  private func save() {
    Task {
      do {
        saving = true
        try await viewModel.edit {
          $0.owner = document.owner
          $0.permissions = document.permissions
        }
        saving = false
        dismiss()
      } catch {
        saving = false
        Logger.shared.error("Error updating document: \(error)")
        errorController.push(mutationError: error)
      }
    }
  }

  var body: some View {
    NavigationStack {
      PermissionsEditView(object: $document, original: viewModel.savedDocument)
        .navigationTitle(.permissions(.title))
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
              .disabled(!hasChanges)
            }
          }
        }
    }
    .interactiveDismissDisabled(saving || hasChanges)
  }
}
