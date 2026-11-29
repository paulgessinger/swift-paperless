//
//  LinkedDocumentsAspect.swift
//  swift-paperless
//

import AppShared
import SwiftUI
import os

/// A document link field, listing the cached titles of the documents it links.
struct LinkedDocumentsAspect: View {
  let title: String
  let ids: [UInt]
  let systemImage: String
  let action: () -> Void
  let transitionID: TransitionID
  let namespace: Namespace.ID
  let accessory: EditableAspect.Accessory

  @Environment(DocumentStore.self) private var store

  @State private var titles: [UInt: String] = [:]

  var body: some View {
    EditableAspect(
      title: title,
      label: .lines(LinkedDocuments(ids: ids, titles: titles).lines),
      systemImage: systemImage,
      action: action,
      transitionID: transitionID,
      namespace: namespace,
      accessory: accessory,
      wide: true
    )
    .task(id: ids) {
      do {
        for try await titles in store.observeDocumentTitles(ids: ids) {
          self.titles = titles
        }
      } catch is CancellationError {
      } catch {
        Logger.shared.error("Observing linked document titles failed: \(error)")
      }
    }
  }
}
