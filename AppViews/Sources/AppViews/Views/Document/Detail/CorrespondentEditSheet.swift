//
//  CorrespondentEditSheet.swift
//  AppViews
//
//  Created by Paul Gessinger on 21.02.26.
//

import AppShared
import DataModel
import Networking
import SwiftUI

public struct CorrespondentEditSheet<Editor: DocumentFieldEditor>: View {
  @Bindable var viewModel: Editor

  public init(viewModel: Editor) {
    self.viewModel = viewModel
  }

  @Environment(DocumentStore.self) private var store

  private struct CreateCorrespondentView: View {
    @Environment(DocumentStore.self) private var store
    @EnvironmentObject private var errorController: ErrorController
    @Environment(\.dismiss) private var dismiss

    let onCreated: (Correspondent) -> Void

    var body: some View {
      CorrespondentEditView<ProtoCorrespondent>(onSave: { value in
        Task {
          do {
            let correspondent = try await store.create(correspondent: value)
            onCreated(correspondent)
            dismiss()
          } catch {
            errorController.push(mutationError: error)
          }
        }
      })
      .navigationTitle(Text(.app(.correspondentCreateTitle)))
      .navigationBarTitleDisplayMode(.inline)
    }
  }

  public var body: some View {
    SingleSelectPickerSheet(
      viewModel: viewModel,
      storeKeyPath: \.correspondents,
      keyPath: \.correspondent,
      navigationTitle: .app(.correspondent),
      listSectionTitle: .app(.correspondents),
      notAssignedLabel: .app(.correspondentNotAssignedPicker),
      canCreate: store.permissions.test(.add, for: .correspondent),
      suggestions: viewModel.suggestions.correspondents,
      quickCreate: { name in
        try await store.create(correspondent: ProtoCorrespondent(name: name))
      },
      createView: { onCreated in
        CreateCorrespondentView(onCreated: onCreated)
      }
    )
  }
}
