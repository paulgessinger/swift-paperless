//
//  FieldSelectionEditor.swift
//  AppViews
//

import AppShared
import SwiftUI

/// A field that ``FieldSelectionEditor`` can list.
public struct FieldSelectionOption: Identifiable, Equatable {
  public let key: String
  public let name: String
  public let systemImage: String

  public var id: String { key }

  public init(key: String, name: String, systemImage: String) {
    self.key = key
    self.name = name
    self.systemImage = systemImage
  }
}

/// Picks and orders the fields shown somewhere. Changes are handed to `onChange`
/// as they are made.
public struct FieldSelectionEditor: View {
  private let available: [String]
  private let option: (String) -> FieldSelectionOption
  private let footer: LocalizedStringResource?
  private let onChange: ([String]?) -> Void

  /// Taken from `stored` once: the store sees writes asynchronously, so an
  /// earlier write could come back after a later edit and undo it.
  @State private var draft: FieldSelectionDraft

  /// - Parameters:
  ///   - stored: The selection when the editor opens, `nil` for the default.
  ///     Later changes to it, such as from another window, show only when the
  ///     editor is opened again.
  ///   - available: The keys that can be picked, in the order the hidden ones are
  ///     listed in.
  ///   - option: How to show a key. Also called for keys that are selected but
  ///     not available.
  ///   - onChange: Takes the selection to store, `nil` for the default.
  public init(
    stored: [String]?, defaults: [String], available: [String],
    footer: LocalizedStringResource? = nil,
    option: @escaping (String) -> FieldSelectionOption,
    onChange: @escaping ([String]?) -> Void
  ) {
    self.available = available
    self.option = option
    self.footer = footer
    self.onChange = onChange
    _draft = State(initialValue: FieldSelectionDraft(stored: stored, defaults: defaults))
  }

  public var body: some View {
    List {
      Section {
        // Identified per section: a row that kept its identity across sections
        // would keep the hidden section's cell, which has no drag handle.
        ForEach(draft.shown.map { RowID(key: $0, isShown: true) }, id: \.self) {
          row($0.key, isShown: true)
        }
        .onMove { draft.move(from: $0, to: $1) }
      } header: {
        Text(.settings(.fieldSelectionShown))
      } footer: {
        if let footer { Text(footer) }
      }

      let hidden = draft.hidden(from: available)
      if !hidden.isEmpty {
        Section {
          ForEach(hidden.map { RowID(key: $0, isShown: false) }, id: \.self) {
            row($0.key, isShown: false)
          }
        } header: {
          Text(.settings(.fieldSelectionHidden))
        }
      }

      if !draft.isDefault {
        Button {
          draft.reset()
        } label: {
          Label(localized: .settings(.fieldSelectionReset), systemImage: "arrow.counterclockwise")
            .frame(maxWidth: .infinity, alignment: .center)
        }
      }
    }
    // Always editing, for the drag handles.
    .environment(\.editMode, .constant(.active))
    .animation(.spring, value: draft)
    .onChange(of: draft) { old, new in
      guard new.stored != old.stored else { return }
      onChange(new.stored)
    }
  }

  private struct RowID: Hashable {
    let key: String
    let isShown: Bool
  }

  private func row(_ key: String, isShown: Bool) -> some View {
    let option = option(key)
    return HStack(spacing: 12) {
      Button {
        if isShown { draft.hide(key) } else { draft.show(key) }
      } label: {
        Image(systemName: isShown ? "minus.circle.fill" : "plus.circle.fill")
          .symbolRenderingMode(.palette)
          .foregroundStyle(.white, isShown ? .red : .green)
          .imageScale(.large)
      }
      // Keeps the rest of the row from triggering the button.
      .buttonStyle(.borderless)
      .accessibilityLabel(
        Text(
          isShown
            ? .settings(.fieldSelectionHide(option.name))
            : .settings(.fieldSelectionShow(option.name))))

      Image(systemName: option.systemImage)
        .foregroundStyle(.secondary)
        .frame(width: 24)
        .accessibilityHidden(true)

      Text(option.name)
    }
  }
}

#Preview {
  let options = ["asn", "correspondent", "created", "owner"]
  NavigationStack {
    FieldSelectionEditor(
      stored: ["owner", "gone"], defaults: options, available: options + ["custom_field_1"],
      option: { .init(key: $0, name: $0.capitalized, systemImage: "doc") },
      onChange: { _ in })
  }
}
