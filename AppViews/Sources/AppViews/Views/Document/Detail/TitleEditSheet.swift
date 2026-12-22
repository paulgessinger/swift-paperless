//
//  TitleEditSheet.swift
//  AppViews
//
//  Created by Paul Gessinger on 01.04.26.
//

import AppShared
import DataModel
import Networking
import SwiftUI

// Paperless-ngx rejects titles longer than this; clamp at the source so
// the user gets immediate feedback rather than a save-time error.
private let titleCharacterLimit = 128

public struct TitleEditSheet<Editor: DocumentFieldEditor>: View {
  @Bindable var viewModel: Editor

  public init(viewModel: Editor) {
    self.viewModel = viewModel
  }

  @Environment(DocumentStore.self) private var store
  @EnvironmentObject private var errorController: ErrorController
  @Environment(\.dismiss) private var dismiss

  @State private var title = ""
  @State private var saving = false
  @FocusState private var focused: Bool

  private func save() {
    Task {
      let origTitle = viewModel.document.title
      do {
        saving = true
        viewModel.document.title = title.trimmingCharacters(in: .whitespaces)
        try await viewModel.updateDocument()
        Haptics.shared.notification(.success)
        saving = false
        dismiss()
      } catch {
        saving = false
        viewModel.document.title = origTitle
        errorController.push(mutationError: error)
      }
    }
  }

  public var body: some View {
    NavigationStack {
      ScrollView(.vertical) {
        CustomSection {
          CustomSectionRow {
            VStack(alignment: .leading, spacing: 6) {
              // `.top`, not `.firstTextBaseline`: an empty vertical-axis TextField
              // reports a bogus baseline, which pushes it down below the button.
              HStack(alignment: .top) {
                TextField(
                  String(localized: .app(.documentEditTitleLabel)),
                  text: $title,
                  axis: .vertical
                )
                .focused($focused)
                .onChange(of: title) { _, newValue in
                  // Server-side limit; truncate inline so the user sees the
                  // cap rather than getting an error on save.
                  if newValue.count > titleCharacterLimit {
                    title = String(newValue.prefix(titleCharacterLimit))
                  }
                }

                // Inline rather than `.clearable()`, which owns its own focus state.
                Button {
                  title = ""
                  focused = true
                } label: {
                  Label(String(localized: .app(.clearText)), systemImage: "xmark.circle.fill")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.gray)
                }
                .buttonStyle(.plain)
                .opacity(title.isEmpty ? 0 : 1)
                .disabled(saving)
              }

              Text("\(title.count) / \(titleCharacterLimit)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(
                  title.count >= titleCharacterLimit ? .secondary : .tertiary
                )
            }
          }
        }
      }
      .customSectionBackground(.thickMaterial)
      .scrollBounceBehavior(.basedOnSize)
      .navigationTitle(.app(.title))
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
            .disabled(
              (title.trimmingCharacters(in: .whitespaces).isEmpty && !viewModel.allowsEmptyTitle)
                || title == viewModel.document.title)
          }
        }
      }
    }
    .interactiveDismissDisabled(saving || title != viewModel.document.title)
    .onAppear {
      title = viewModel.document.title
      focused = true
    }
  }
}
