//
//  StoragePathEditSheet.swift
//  AppViews
//
//  Created by Paul Gessinger on 04.04.26.
//

import AppShared
import DataModel
import Networking
import SwiftUI

public struct StoragePathEditSheet<Editor: DocumentFieldEditor>: View {
  @Bindable var viewModel: Editor

  public init(viewModel: Editor) {
    self.viewModel = viewModel
  }

  @Environment(DocumentStore.self) private var store

  private struct CreateStoragePathView: View {
    @Environment(DocumentStore.self) private var store
    @EnvironmentObject private var errorController: ErrorController
    @Environment(\.dismiss) private var dismiss

    let onCreated: (StoragePath) -> Void

    var body: some View {
      StoragePathEditView<ProtoStoragePath>(onSave: { value in
        Task {
          do {
            let storagePath = try await store.create(storagePath: value)
            onCreated(storagePath)
            dismiss()
          } catch {
            errorController.push(mutationError: error)
          }
        }
      })
      .navigationTitle(Text(.app(.storagePathCreateTitle)))
      .navigationBarTitleDisplayMode(.inline)
    }
  }

  public var body: some View {
    SingleSelectPickerSheet(
      viewModel: viewModel,
      storeKeyPath: \.storagePaths,
      keyPath: \.storagePath,
      navigationTitle: .app(.storagePath),
      listSectionTitle: .app(.storagePaths),
      notAssignedLabel: .app(.storagePathNotAssignedPicker),
      canCreate: store.permissions.test(.add, for: .storagePath),
      suggestions: viewModel.suggestions.storagePaths,
      createView: { onCreated in
        CreateStoragePathView(onCreated: onCreated)
      }
    )
  }
}
