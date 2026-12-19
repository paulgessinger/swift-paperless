//
//  AddDocumentSheet.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI
import os

/// Edits the drafts of one import session and saves them for upload, one
/// after the other. A saved document uploads while the next is edited.
///
/// Closing with unsaved drafts asks whether to keep or discard them; kept
/// drafts stay in Activity.
public struct AddDocumentSheet<Header: View>: View {
  @State private var session: ImportEditSession
  let onSaved: (PendingImport) -> Void
  let onClose: (() -> Void)?
  let header: Header

  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var errorController: ErrorController

  @State private var saving = false
  @State private var showCloseDialog = false

  /// - Parameters:
  ///   - onSaved: called for each draft saved for upload.
  ///   - onClose: called in place of dismissing, where the sheet is not a
  ///     presentation of its own, as in the Share Extension.
  ///   - header: shown in the form above the fields.
  public init(
    session: ImportEditSession, onSaved: @escaping (PendingImport) -> Void = { _ in },
    onClose: (() -> Void)? = nil, @ViewBuilder header: () -> Header = { EmptyView() }
  ) {
    _session = State(initialValue: session)
    self.onSaved = onSaved
    self.onClose = onClose
    self.header = header()
  }

  private func finish() {
    if let onClose { onClose() } else { dismiss() }
  }

  private func save() {
    guard !saving else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        let saved = session.current.pending
        let finished = try await session.saveCurrent()
        Haptics.shared.notification(.success)
        onSaved(saved)
        if finished { finish() }
      } catch {
        Logger.shared.error("Saving an import failed: \(error)")
        errorController.push(error: error)
      }
    }
  }

  private func close() {
    if session.unsaved.isEmpty || !session.isNew {
      finish()
    } else {
      showCloseDialog = true
    }
  }

  private func discardAndClose() {
    Task {
      do {
        try await session.discardUnsaved()
      } catch {
        Logger.shared.error("Discarding drafts failed: \(error)")
        errorController.push(error: error)
      }
      finish()
    }
  }

  private var pager: some View {
    HStack(spacing: 20) {
      Button {
        session.go(-1)
      } label: {
        Image(systemName: "chevron.left")
          .frame(width: 44, height: 44)
          .contentShape(.rect)
      }
      .disabled(!session.canGoBack)
      .accessibilityLabel(Text(.imports(.pagerPrevious)))

      Text(.imports(.pagerPosition(session.index + 1, session.count)))
        .font(.subheadline.weight(.semibold))
        .monospacedDigit()
        .contentTransition(.numericText())

      Button {
        session.go(1)
      } label: {
        Image(systemName: "chevron.right")
          .frame(width: 44, height: 44)
          .contentShape(.rect)
      }
      .disabled(!session.canGoForward)
      .accessibilityLabel(Text(.imports(.pagerNext)))
    }
    .padding(.horizontal, 8)
    .backport.glassEffect(.regular, in: Capsule(), orFill: .regularMaterial)
    .padding(.bottom, 8)
  }

  public var body: some View {
    NavigationStack {
      ImportDraftForm(editor: session.current) { header }
        .id(session.current.id)
        .navigationTitle(Text(.app(.documentAdd)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            CancelIconButton(action: close)
          }
          ToolbarItem(placement: .confirmationAction) {
            if saving {
              ProgressView()
            } else {
              Button(String(localized: .app(.save)), action: save)
                .fontWeight(.semibold)
            }
          }
        }
        .safeAreaInset(edge: .bottom) {
          if session.count > 1 {
            pager
          }
        }
        .animation(.default, value: session.index)
    }
    .interactiveDismissDisabled(session.isNew && !session.unsaved.isEmpty)
    .confirmationDialog(
      Text(String(localized: .imports(.closeTitle(session.unsaved.count)))),
      isPresented: $showCloseDialog,
      titleVisibility: .visible
    ) {
      Button(String(localized: .imports(.closeKeep(session.unsaved.count)))) {
        finish()
      }
      Button(String(localized: .imports(.closeDiscard(session.unsaved.count))), role: .destructive)
      {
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
