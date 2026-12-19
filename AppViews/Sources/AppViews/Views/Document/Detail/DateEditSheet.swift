//
//  DateEditSheet.swift
//  AppViews
//
//  Created by Paul Gessinger on 05.04.26.
//

import AppShared
import DataModel
import Networking
import SwiftUI

public struct DateEditSheet<Editor: DocumentFieldEditor>: View {
  @Bindable var viewModel: Editor

  @Environment(DocumentStore.self) private var store
  @EnvironmentObject private var errorController: ErrorController
  @Environment(\.dismiss) private var dismiss

  @State private var date: Date
  @State private var saving = false

  private var suggestedDates: [Date] {
    (viewModel.suggestions.dates).filter {
      !Calendar.current.isDate($0, inSameDayAs: date)
    }
  }

  public init(viewModel: Editor) {
    self.viewModel = viewModel
    _date = State(initialValue: viewModel.document.editableCreated ?? .now)
  }

  private func save() {
    Task {
      do {
        saving = true
        try await viewModel.updateDocument { $0.editableCreated = date }
        Haptics.shared.notification(.success)
        saving = false
        dismiss()
      } catch {
        saving = false
        errorController.push(mutationError: error)
      }
    }
  }

  private func remove() {
    Task {
      do {
        saving = true
        try await viewModel.updateDocument { $0.editableCreated = nil }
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
      ScrollView(.vertical) {
        CustomSection {
          VStack(alignment: .leading, spacing: 0) {
            CustomSectionRow {
              DatePicker(
                String(localized: .app(.documentEditCreatedDateLabel)),
                selection: $date,
                displayedComponents: .date
              )
            }

            if viewModel.allowsRemovingCreated, viewModel.document.editableCreated != nil {
              Divider()
              Button(role: .destructive) {
                remove()
              } label: {
                CustomSectionRow {
                  Text(.imports(.dateRemove))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
              }
              .buttonStyle(.plain)
              .foregroundStyle(.red)
              .disabled(saving)
            }

            if !suggestedDates.isEmpty {
              SuggestionsRow {
                ForEach(suggestedDates, id: \.self) { suggestedDate in
                  SuggestionPill(text: suggestedDate.formatted(date: .numeric, time: .omitted)) {
                    date = suggestedDate
                  }
                }
              }
            }
          }
        }
      }
      .customSectionBackground(.thickMaterial)
      .scrollBounceBehavior(.basedOnSize)
      .onChange(of: date) {
        save()
      }
      .navigationTitle(.app(.documentEditCreatedDateLabel))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          CancelIconButton()
        }
        ToolbarItem(placement: .confirmationAction) {
          if saving {
            ProgressView()
          } else if viewModel.document.editableCreated == nil {
            // Without a date the picker shows today, which picking today
            // would not change.
            SaveButton {
              save()
            }
          }
        }
      }
    }
    .interactiveDismissDisabled(saving)
  }
}
