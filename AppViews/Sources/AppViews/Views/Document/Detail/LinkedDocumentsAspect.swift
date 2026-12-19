//
//  LinkedDocumentsAspect.swift
//  AppViews
//

import AppShared
import SwiftUI
import os

/// A document link field, listing the cached titles of the documents it links.
public struct LinkedDocumentsAspect: View {
  let title: String
  let ids: [UInt]
  let systemImage: String
  let action: () -> Void
  let transitionID: TransitionID
  let namespace: Namespace.ID
  let accessory: EditableAspect.Accessory

  /// `nil` where a linked document cannot be opened.
  let open: ((UInt) -> Void)?

  @Environment(DocumentStore.self) private var store

  @State private var titles: [UInt: String] = [:]

  public init(
    title: String, ids: [UInt], systemImage: String, action: @escaping () -> Void,
    transitionID: TransitionID, namespace: Namespace.ID, accessory: EditableAspect.Accessory,
    open: ((UInt) -> Void)?
  ) {
    self.title = title
    self.ids = ids
    self.systemImage = systemImage
    self.action = action
    self.transitionID = transitionID
    self.namespace = namespace
    self.accessory = accessory
    self.open = open
  }

  private var openItems: [EditableAspect.OpenItem] {
    guard let open else { return [] }
    var seen = Set<UInt>()
    return ids.filter { seen.insert($0).inserted }.map { id in
      EditableAspect.OpenItem(
        id: String(id), title: titles[id] ?? "#\(id)", open: { open(id) })
    }
  }

  public var body: some View {
    EditableAspect(
      title: title,
      label: .lines(LinkedDocuments(ids: ids, titles: titles).lines),
      systemImage: systemImage,
      action: action,
      transitionID: transitionID,
      namespace: namespace,
      accessory: accessory,
      wide: true,
      openItems: openItems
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
