//
//  DetailFieldsView.swift
//  AppViews
//

import AppShared
import SwiftUI

/// Picks the fields the document detail view shows on the active server.
public struct DetailFieldsView: View {
  @Environment(DocumentStore.self) private var store
  @Environment(ConnectionManager.self) private var connectionManager

  public init() {}

  private var footer: LocalizedStringResource? {
    guard let id = store.activeServerID, let connection = connectionManager.connections[id]
    else { return nil }
    let name = connection.friendlyName.flatMap { $0.isEmpty ? nil : $0 } ?? connection.label
    return .settings(.detailFieldsDescription(name))
  }

  private var canViewCustomFields: Bool {
    store.permissions.test(.view, for: .customField)
  }

  private func option(_ key: String) -> FieldSelectionOption {
    let field = DetailField(rawValue: key)
    // The cache keeps definitions after the permission is revoked.
    let customFields = canViewCustomFields ? store.customFields : [:]
    return FieldSelectionOption(
      key: key,
      name: field.localizedName(customFields: customFields),
      systemImage: field.systemImage(customFields: customFields))
  }

  public var body: some View {
    FieldSelectionEditor(
      stored: store.fieldSelection(for: .detail),
      defaults: DetailLayout.defaults.map(\.rawValue),
      available: DetailLayout.available(
        customFields: store.customFields, canViewCustomFields: canViewCustomFields
      ).map(\.rawValue),
      footer: footer,
      option: option,
      onChange: { store.setFieldSelection($0, for: .detail) }
    )
    // The editor keeps its own copy of the selection, which is per server.
    .id(store.activeServerID)
    .navigationTitle(Text(.settings(.detailFields)))
    .navigationBarTitleDisplayMode(.inline)
  }
}
