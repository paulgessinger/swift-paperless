//
//  DocumentDetailCover.swift
//  swift-paperless
//

import AppShared
import AppViews
import DataModel
import SwiftUI

/// Prototype switch: open a document as a zooming full-screen cover instead of
/// pushing it. Compact width only.
enum DocumentDetailCoverPrototype {
  static let storageKey = "DebugDocumentDetailCover"
  static let defaultValue = true
}

extension EnvironmentValues {
  /// Namespace the document list's rows publish their zoom source in.
  @Entry var documentZoomNamespace: Namespace.ID?
}

/// A document presented as a full-screen cover. The pencil button stands in for
/// unsaved edits, to try how the cover holds while a document is dirty.
struct DocumentDetailCover: View {
  let store: DocumentStore
  let document: Document
  @Binding var navPath: [NavigationState]
  let namespace: Namespace.ID

  @State private var fakeUnsavedChanges = false
  @State private var showCloseConfirmation = false

  private func close() {
    navPath = []
  }

  var body: some View {
    NavigationStack {
      DocumentDetailView(store: store, document: document, navPath: $navPath)
        .toolbar {
          ToolbarItem(placement: .topBarLeading) {
            Button {
              if fakeUnsavedChanges {
                showCloseConfirmation = true
              } else {
                close()
              }
            } label: {
              Label {
                Text(verbatim: "Close")
              } icon: {
                Image(systemName: "xmark")
              }
            }
            .confirmationDialog(
              Text(verbatim: "Unsaved changes (simulated)"),
              isPresented: $showCloseConfirmation,
              titleVisibility: .visible
            ) {
              Button {
                close()
              } label: {
                Text(verbatim: "Save")
              }
              Button(role: .destructive) {
                close()
              } label: {
                Text(verbatim: "Discard")
              }
            }
          }
          ToolbarItem(placement: .topBarLeading) {
            Button {
              fakeUnsavedChanges.toggle()
            } label: {
              Label {
                Text(verbatim: "Simulate unsaved changes")
              } icon: {
                Image(systemName: fakeUnsavedChanges ? "pencil.circle.fill" : "pencil.circle")
              }
            }
            .tint(fakeUnsavedChanges ? .orange : nil)
          }
        }
    }
    .backport.navigationTransitionZoom(sourceID: document.id, in: namespace)
    .interactiveDismissDisabled(fakeUnsavedChanges)
  }
}
