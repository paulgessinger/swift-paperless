//
//  DocumentDetailView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 16.06.2024.
//

import AppShared
import AppViews
import DataModel
import Networking
import SwiftUI

@MainActor
protocol DocumentDetailViewProtocol: View {
  init(
    store: DocumentStore,
    connection: Connection?,
    document: Document,
    navPath: Binding<[NavigationState]>?)
}

extension EnvironmentValues {
  /// The document detail is the detail column of the iPad split view, which
  /// shows the document selected in the list.
  @Entry var isSplitViewDetail = false
  /// The document detail was pushed from another one that has no navigation
  /// path, so it goes back by dismissing.
  @Entry var isPushedWithoutPath = false
}

struct DocumentDetailView: View {
  private var store: DocumentStore
  @Environment(ConnectionManager.self) private var connectionManager
  @State var document: Document
  var navPath: Binding<[NavigationState]>?

  init(
    store: DocumentStore,
    document: Document,
    navPath: Binding<[NavigationState]>? = nil
  ) {
    self.store = store
    self.document = document
    self.navPath = navPath
  }

  var body: some View {
    DocumentDetailViewV4(
      store: store,
      connection: connectionManager.connection,
      document: document,
      navPath: navPath
    )
  }
}
