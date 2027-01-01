//
//  AddDocumentSheet.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI
import os

/// Edits one draft and saves it for upload.
///
/// Closing a new draft asks whether to keep or discard it; a kept draft stays
/// in Uploads.
public struct AddDocumentSheet<Header: View>: View {
  @State private var session: ImportEditSession
  let onSaved: (PendingImport) -> Void
  let onClose: (() -> Void)?
  let pushed: Bool
  let header: Header

  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var errorController: ErrorController

  @State private var saving = false
  @State private var showCloseDialog = false

  /// - Parameters:
  ///   - onSaved: called when the draft was saved for upload.
  ///   - onClose: called in place of dismissing, where the sheet is not a
  ///     presentation of its own, as in the Share Extension.
  ///   - pushed: shown in a navigation stack that is already there, with its
  ///     back button in place of the close button. Edits are written to the
  ///     draft as they are made, so going back keeps them.
  ///   - header: shown in the form above the fields.
  public init(
    session: ImportEditSession, onSaved: @escaping (PendingImport) -> Void = { _ in },
    onClose: (() -> Void)? = nil, pushed: Bool = false,
    @ViewBuilder header: () -> Header = { EmptyView() }
  ) {
    _session = State(initialValue: session)
    self.onSaved = onSaved
    self.onClose = onClose
    self.pushed = pushed
    self.header = header()
  }

  private func finish() {
    if let onClose { onClose() } else { dismiss() }
  }

  private var keepForApp: (() -> Void)? {
    onClose == nil ? nil : { finish() }
  }

  /// The smaller images are being made, and the draft does not know of them yet.
  private var isPreparing: Bool { session.editor.pendingReduction != nil }

  private func save() {
    guard !saving, !isPreparing else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        try await session.save()
        Haptics.shared.notification(.success)
        onSaved(session.editor.pending)
        finish()
      } catch {
        Logger.shared.error("Saving an import failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  private func close() {
    if session.isNew {
      showCloseDialog = true
    } else {
      finish()
    }
  }

  private func discardAndClose() {
    Task {
      do {
        try await session.discard()
        finish()
      } catch {
        Logger.shared.error("Discarding a draft failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  public var body: some View {
    Group {
      if pushed {
        content
      } else {
        NavigationStack { content }
          .interactiveDismissDisabled(session.isNew)
      }
    }
    // Edits are in the draft already.
    .environment(\.keepImportsForApp, keepForApp)
  }

  private var content: some View {
    ImportDraftForm(editor: session.editor) { header }
      .navigationTitle(Text(.app(.documentAdd)))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if !pushed {
          ToolbarItem(placement: .cancellationAction) {
            CancelIconButton(action: close)
              .disabled(isPreparing)
              // Anchored to the button that opens it.
              .confirmationDialog(
                Text(String(localized: .imports(.closeTitle(1)))),
                isPresented: $showCloseDialog,
                titleVisibility: .visible
              ) {
                Button(String(localized: .imports(.closeKeep(1)))) {
                  finish()
                }
                Button(String(localized: .imports(.closeDiscard(1))), role: .destructive) {
                  discardAndClose()
                }
                // Not a cancel action: the system hides that one where the dialog is a
                // popover.
                Button(String(localized: .imports(.closeContinue))) {}
              } message: {
                Text(.imports(.closeMessage))
              }
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          if saving || isPreparing {
            ProgressView()
          } else {
            Button(String(localized: .imports(.upload)), action: save)
              .fontWeight(.semibold)
          }
        }
      }
  }
}
