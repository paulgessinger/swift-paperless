//
//  DocumentDetailCover.swift
//  swift-paperless
//

import AppShared
import AppViews
import Common
import DataModel
import SwiftUI

/// Prototype switch: open a document as a zooming sheet instead of pushing it. Compact width only.
enum DocumentDetailCoverSwitch {
  static let storageKey = "DebugDocumentDetailCover"
  static let defaultValue = true
}

extension DocumentEditSession {
  /// Saves and shows a failure, unless the save was cancelled.
  /// - Returns: Whether everything is saved, edits made in the meantime included.
  @discardableResult
  func save(in store: DocumentStore, reportingTo errorController: ErrorController) async -> Bool {
    do {
      try await save(in: store)
      Haptics.shared.notification(.success)
      return !hasUnsavedChanges
    } catch  where error.isCancellationError {
      return false
    } catch {
      errorController.push(mutationError: error)
      return false
    }
  }
}

/// A document presented as a sheet that zooms out of its list thumbnail. The
/// first document in `navPath` is the sheet's own; documents opened from it are
/// pushed inside the sheet. Edits to all of them collect until they are saved
/// together, and the sheet can't be swiped away before that.
struct DocumentDetailCover: View {
  let store: DocumentStore
  let document: Document
  @Binding var navPath: [NavigationState]
  /// Follows whether closing the sheet would lose edits. The presenter resets it
  /// when the sheet is gone.
  @Binding var hasUnsavedChanges: Bool
  let namespace: Namespace.ID

  @EnvironmentObject private var errorController: ErrorController
  @State private var editSession = DocumentEditSession(collectsEdits: true)

  private var isDirty: Bool { editSession.hasUnsavedChanges || editSession.isSaving }

  private var pushedPath: Binding<[NavigationState]> {
    Binding(
      get: { Array(navPath.dropFirst()) },
      set: { path in
        guard let root = navPath.first else { return }
        navPath = [root] + path
      })
  }

  private func close() {
    editSession.cancelSave()
    navPath = []
  }

  private func saveAndClose() {
    Task {
      if await editSession.save(in: store, reportingTo: errorController) { close() }
    }
  }

  /// A menu rather than a confirmation dialog: a dialog runs its action only
  /// once it has animated out, which delays closing the sheet.
  @ViewBuilder
  private var closeButton: some View {
    if isDirty {
      Menu {
        if editSession.isSaving {
          Section(String(localized: .app(.documentEditsStillSaving))) {
            Button(String(localized: .app(.documentEditsCloseWithoutWaiting)), role: .destructive) {
              close()
            }
          }
        } else {
          Section(String(localized: .app(.documentEditsUnsaved))) {
            Button(action: saveAndClose) {
              Label(localized: .app(.documentEditsSaveAndClose), systemImage: "checkmark")
            }
            Button(role: .destructive, action: close) {
              Label(localized: .app(.documentEditsDiscardAndClose), systemImage: "trash")
            }
          }
        }
      } label: {
        Label(localized: .app(.back), systemImage: "xmark")
      }
    } else {
      CancelIconButton(action: close)
    }
  }

  var body: some View {
    NavigationStack(path: pushedPath) {
      DocumentDetailView(store: store, document: document, navPath: $navPath)
        .toolbar {
          ToolbarItem(placement: .topBarLeading) { closeButton }
        }
        .navigationDestination(for: NavigationState.self) { state in
          if case .detail(let document) = state {
            DocumentDetailView(store: store, document: document, navPath: $navPath)
          }
        }
    }
    .environment(editSession)
    .backport.navigationTransitionZoom(sourceID: document.id, in: namespace)
    .interactiveDismissDisabled(isDirty)
    .onChange(of: isDirty) { hasUnsavedChanges = isDirty }
  }
}
