//
//  DiscoveredServersView.swift
//  swift-paperless
//

import AppShared
import SwiftUI

/// The onboarding step after the welcome on a new or restored device: the
/// servers iCloud Keychain brought from the user's other devices.
struct DiscoveredServersView: View {
  let servers: [StoredConnection]
  let onContinue: () -> Void
  let onAddAnother: () -> Void

  var body: some View {
    VStack(spacing: 24) {
      VStack(spacing: 12) {
        Image(systemName: "key.icloud")
          .font(.system(size: 48))
          .foregroundStyle(.accent)
        Text(.settings(.discoveredServersTitle))
          .font(.title2.bold())
          .multilineTextAlignment(.center)
        Text(.settings(.discoveredServersMessage))
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .padding(.top, 48)

      List(servers) { server in
        VStack(alignment: .leading) {
          if let name = server.friendlyName, !name.isEmpty {
            Text(name)
          }
          Text(server.label)
            .font(.footnote.monospaced())
            .foregroundStyle(.secondary)
        }
      }
      .listStyle(.insetGrouped)

      VStack(spacing: 12) {
        Button(action: onContinue) {
          Text(.login(.continueButtonLabel))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)

        Button(action: onAddAnother) {
          Text(.settings(.discoveredServersAddAnother))
            .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
      }
      .padding(.horizontal)
      .padding(.bottom)
    }
  }
}
