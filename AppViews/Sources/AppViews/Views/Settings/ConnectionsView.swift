//
//  ConnectionsView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 11.04.2024.
//

import AppShared
import Common
import Networking
import Persistence
import SwiftUI
import os

extension StoredConnection {
  fileprivate var nonEmptyFriendlyName: String? {
    guard let friendlyName, !friendlyName.isEmpty else { return nil }
    return friendlyName
  }
}

extension ConnectionManager {
  /// How a server is listed: its friendly name, and its address with the user
  /// name where several logins share it.
  func title(of connection: StoredConnection) -> (name: String?, address: String) {
    (
      connection.nonEmptyFriendlyName,
      isServerUnique(connection.url) ? connection.shortLabel : connection.label
    )
  }
}

/// The servers as buttons of a menu, with `selected` disabled.
struct ConnectionSelectionViews: View {
  let connectionManager: ConnectionManager
  let selected: UUID?
  let onSelect: (StoredConnection) -> Void

  var body: some View {
    ForEach(
      connectionManager.connections.values.sorted(by: {
        $0.url.absoluteString < $1.url.absoluteString
      })
    ) { conn in
      Button {
        onSelect(conn)
      } label: {
        let title = connectionManager.title(of: conn)
        let text = title.name.map { "\($0) (\(title.address))" } ?? title.address
        HStack {
          // Bit of a hack to have by-character line breaks
          Text(text.map { String($0) }.joined(separator: "\u{200B}"))
          if connectionManager.needsAuth(for: conn.id) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
              .foregroundStyle(.orange)
          }
        }
      }
      .disabled(conn.id == selected)
    }
  }
}

public struct ConnectionsView: View {
  private var connectionManager: ConnectionManager
  @Binding public var showLoginSheet: Bool

  @ScaledMetric(relativeTo: .title) private var plusIconSize = 18.0

  @State private var extraHeaders: [Connection.HeaderValue] = []

  @State private var logoutRequested = false

  @State private var updateAvailable = false

  private var backendVersion: Version? {
    connectionManager.storedConnection?.knownVersions?.backendVersion
  }

  @State private var showExtraHeader = false

  @Environment(DocumentStore.self) private var store
  @Environment(ImportActivityModel.self) private var activity: ImportActivityModel?

  /// Shows the pending imports, for a look before they go with their server.
  let reviewImports: (() -> Void)?

  /// The active server's imports that exist only on this device.
  private var unsentImports: Int {
    guard let id = connectionManager.activeConnectionId else { return 0 }
    return activity?.unsentCount(serverID: id) ?? 0
  }

  public init(
    connectionManager: ConnectionManager, showLoginSheet: Binding<Bool>,
    reviewImports: (() -> Void)? = nil
  ) {
    self.connectionManager = connectionManager
    self.reviewImports = reviewImports
    _extraHeaders = State(initialValue: connectionManager.storedConnection?.extraHeaders ?? [])
    _showLoginSheet = showLoginSheet
  }

  private func updateExtraHeaders() {
    Logger.shared.trace("Extra header manipulated in ConnectionsView")
    let existing = connectionManager.connection?.extraHeaders ?? []
    if existing != extraHeaders {
      Logger.shared.info("Active connection extra headers have changed")
      connectionManager.setExtraHeaders(extraHeaders)
      if let stored = connectionManager.storedConnection {
        Task {
          // Rebuild the *whole* stack, exactly as the app shell and the SyncEngine
          // do, so this path cannot drift from them. Both layers matter here: the
          // needs-auth decoration because a bare repository 401s without ever
          // flipping the flag (and 401s are suppressed on the assumption the
          // connection banner covers them), and the caching wrapper because the
          // store detaches its ElementStore projection from any repository that
          // fronts no database. The server's session owns that assembly, so this
          // call site can no longer get it wrong — and the header edit reaches the
          // *same* repository the SyncEngine drives, rather than a second one.
          do {
            try await store.activate(connection: stored)
          } catch {
            Logger.shared.error(
              "Could not rebuild repository after extra header change: \(error)")
          }
        }
      }
    }
  }

  public var body: some View {
    Section {
      if let stored = connectionManager.storedConnection {
        if let friendlyName = stored.nonEmptyFriendlyName {
          LabeledContent(.settings(.serverName), value: friendlyName)
        }

        HStack {
          Text(.settings(.activeServerUrl))
          Menu {
            ConnectionSelectionViews(
              connectionManager: connectionManager, selected: connectionManager.activeConnectionId
            ) { connectionManager.setActiveConnection(id: $0.id, animated: false) }
          } label: {
            Text(stored.url.absoluteString)
              .font(.body)
              .foregroundStyle(.gray)
              .frame(maxWidth: .infinity, alignment: .trailing)

            Label(
              String(localized: .settings(.chooseServerAccessibilityLabel)),
              systemImage: "chevron.up.chevron.down"
            )
            .labelStyle(.iconOnly)
            .foregroundStyle(.gray)
          }
        }

        .sheet(isPresented: $showExtraHeader, onDismiss: updateExtraHeaders) {
          NavigationStack {
            ExtraHeadersView(headers: $extraHeaders)
              .navigationBarTitleDisplayMode(.inline)
              .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                  SaveButton {
                    showExtraHeader = false
                  }
                }
              }
          }
        }

        if let backendVersion {
          BackendVersionView(backendVersion: backendVersion, updateAvailable: updateAvailable)
        }

        LabeledContent(.settings(.activeServerUsername), value: stored.user.username)

        LabeledContent(
          .settings(.activeIdentity),
          value: stored.identity ?? String(localized: .login(.noIdentity)))

        NavigationLink {
          PermissionsView(userPermissions: store.permissions, isKnown: store.permissionsKnown)
        } label: {
          Label(localized: .permissions(.title), systemImage: "lock.fill")
        }

        NavigationLink {
          OfflineSyncView()
        } label: {
          Label(
            String(localized: .settings(.offlineSyncTitle)), systemImage: "arrow.down.circle.fill")
        }

        Button(.login(.extraHeaders), systemImage: "list.bullet.rectangle.fill") {
          showExtraHeader = true
        }
        .tint(.primary)

        if let activeId = connectionManager.activeConnectionId,
          connectionManager.needsAuth(for: activeId)
        {
          Button {
            connectionManager.requestReauth(for: activeId)
          } label: {
            Label(
              String(localized: .app(.connectionStatusReauthAction)),
              systemImage: "lock.trianglebadge.exclamationmark")
          }
          .foregroundStyle(.orange)
          .bold()
        }

        Button(role: .destructive) {
          logoutRequested = true
        } label: {
          Label(
            String(localized: .app(.logout)),
            systemImage: "rectangle.portrait.and.arrow.right")
        }
        .foregroundColor(Color.red)
        .bold()

        .confirmationDialog(
          unsentImports > 0
            ? String(localized: .imports(.removeServerTitle(stored.label)))
            : String(localized: .app(.confirmationPromptTitle)),
          isPresented: $logoutRequested, titleVisibility: .visible
        ) {
          if unsentImports > 0 {
            Button(
              String(localized: .imports(.removeServerConfirm(unsentImports))),
              role: .destructive
            ) {
              connectionManager.logout(animated: false)
            }
            if let reviewImports {
              Button(String(localized: .imports(.removeServerReview)), action: reviewImports)
            }
          } else {
            Button(String(localized: .app(.logout)), role: .destructive) {
              connectionManager.logout(animated: false)
            }
          }
          Button(String(localized: .app(.cancel)), role: .cancel) {}
        } message: {
          if unsentImports > 0 {
            Text(String(localized: .imports(.removeServerMessage(unsentImports))))
          }
        }
      }
    } header: {
      HStack {
        Text(.settings(.activeServer))
        Spacer()
        // Escape hatch for features the app doesn't cover yet
        if let url = connectionManager.storedConnection?.url {
          Link(destination: url) {
            HStack(spacing: 4) {
              Image(systemName: "safari").resizable()
                .frame(width: plusIconSize, height: plusIconSize)
              Text(.app(.open))
            }
            .contentShape(.rect)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(.settings(.openServerInBrowser)))
          }
          .buttonStyle(BorderlessButtonStyle())
          .padding(.trailing, 8)
        }
        Button {
          showLoginSheet = true
        } label: {
          Image(systemName: "plus.circle").resizable()
            .frame(width: plusIconSize, height: plusIconSize)
            .accessibilityLabel(Text(.app(.add)))
        }
        .buttonStyle(BorderlessButtonStyle())
      }
    } footer: {
      if let backendVersion, backendVersion < ApiRepository.minimumVersion {
        Text(
          .settings(
            .unsupportedVersion(
              backendVersion.description, ApiRepository.minimumVersion.description)))
      }
    }

    .navigationBarTitleDisplayMode(.inline)

    .task(id: store.activeServerID) {
      guard store.activeServerID != nil else { return }
      updateAvailable = false
      do {
        updateAvailable = try await store.repository.remoteVersion().updateAvailable
      } catch {
        Logger.shared.error("Could not check for a backend update: \(error)")
      }
    }
  }
}

public struct ConnectionQuickChangeMenu: View {
  public init() {}

  @Environment(ConnectionManager.self) private var connectionManager

  public var body: some View {
    if connectionManager.connections.count > 1 {
      Menu {
        ConnectionSelectionViews(
          connectionManager: connectionManager, selected: connectionManager.activeConnectionId
        ) { connectionManager.setActiveConnection(id: $0.id) }
      } label: {
        Label(localized: .settings(.activeServer), systemImage: "server.rack")
      }
    }
  }
}

private struct BackendVersionView: View {

  public let backendVersion: Version
  public let updateAvailable: Bool?

  private let releases = #URL("https://github.com/paperless-ngx/paperless-ngx/releases")

  public var body: some View {
    LabeledContent {
      Text(backendVersion.description)
    } label: {
      Text(.settings(.backendVersion))
      if let updateAvailable {
        if updateAvailable {
          Link(destination: releases) {
            HStack {
              Image(systemName: "arrow.up.circle.fill")
              Text(.settings(.updateAvailable))
            }
          }
          .foregroundStyle(.green)
        } else {
          Text(.settings(.noUpdateAvailable))
        }
      } else {
        HStack {
          ProgressView()
          Text(.settings(.checkingVersion))
        }
      }
    }
    .animation(.default, value: updateAvailable)
  }
}

#Preview {
  @Previewable @State var updateAvailable: Bool? = nil

  Form {
    BackendVersionView(backendVersion: Version(1, 2, 3), updateAvailable: nil)
    BackendVersionView(backendVersion: Version(1, 2, 3), updateAvailable: false)
    BackendVersionView(backendVersion: Version(1, 2, 3), updateAvailable: updateAvailable)
    BackendVersionView(backendVersion: Version(1, 2, 3), updateAvailable: true)
  }

  .task {
    try? await Task.sleep(for: .seconds(1))
    updateAvailable = true
  }
}
