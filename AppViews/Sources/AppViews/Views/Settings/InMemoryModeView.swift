//
//  InMemoryModeView.swift
//  AppViews
//
//  The app-wide setting to keep nothing cached from the servers on the device.
//

import AppShared
import SwiftUI

/// Opens ``InMemoryModeView``, with the choice as its value. Reached from the
/// preferences and, where the setting overrides the server's own, from Offline
/// & Sync.
public struct InMemoryModeLink: View {
  private let appSettings = AppSettings.shared

  public init() {}

  public var body: some View {
    NavigationLink {
      InMemoryModeView()
    } label: {
      LabeledContent(String(localized: .settings(.inMemoryModeTitle))) {
        Text(
          appSettings.keepsCacheInMemory ? .settings(.inMemoryModeOn) : .settings(.inMemoryModeOff))
      }
    }
  }
}

struct InMemoryModeView: View {
  @Environment(ConnectionManager.self) private var connectionManager
  private let appSettings = AppSettings.shared
  @State private var confirmationRequested = false

  /// Turning it on asks first and leaves the toggle off until confirmed.
  /// Turning it off, or taking back a change that has not applied yet, loses
  /// nothing.
  private var isOn: Binding<Bool> {
    Binding(
      get: { appSettings.keepsCacheInMemory },
      set: { enabled in
        if enabled, !connectionManager.keepsCacheInMemory {
          confirmationRequested = true
        } else {
          appSettings.keepsCacheInMemory = enabled
        }
      })
  }

  /// The choice waits for the next launch.
  private var needsRestart: Bool {
    appSettings.keepsCacheInMemory != connectionManager.keepsCacheInMemory
  }

  var body: some View {
    Form {
      Section {
        Toggle(String(localized: .settings(.inMemoryModeToggle)), isOn: isOn)
          .confirmationDialog(
            String(localized: .settings(.inMemoryModeConfirmTitle)),
            isPresented: $confirmationRequested,
            titleVisibility: .visible
          ) {
            Button(String(localized: .settings(.inMemoryModeConfirm)), role: .destructive) {
              appSettings.keepsCacheInMemory = true
            }
            Button(String(localized: .app(.cancel)), role: .cancel) {}
          } message: {
            Text(.settings(.inMemoryModeConfirmMessage))
          }
      } footer: {
        Text(.settings(.inMemoryModeDescription))
      }

      if needsRestart {
        Section {
          Label(
            String(localized: .settings(.inMemoryModeRestart)),
            systemImage: "arrow.clockwise.circle")
        }
      }
    }
    .navigationTitle(Text(.settings(.inMemoryModeTitle)))
    .navigationBarTitleDisplayMode(.inline)
  }
}
