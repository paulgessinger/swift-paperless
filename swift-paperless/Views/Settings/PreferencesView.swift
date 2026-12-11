import AppShared
import AppViews
import DataModel
import LocalAuthentication
import SwiftUI
import os

struct PreferencesView: View {
  @Bindable private var appSettings = AppSettings.shared

  @EnvironmentObject private var biometricLockManager: BiometricLockManager
  @Environment(DocumentStore.self) private var store
  @Environment(ConnectionManager.self) private var connectionManager
  @EnvironmentObject private var errorController: ErrorController
  @State private var switchingKeychainSync = false

  @State private var uploadDefaults: UploadDefaults?

  /// Turning sync off first copies every server's login to this device; the
  /// toggle only moves once that has worked.
  private func setKeychainSync(_ enabled: Bool) {
    switchingKeychainSync = true
    Task {
      defer { switchingKeychainSync = false }
      do {
        try await connectionManager.setKeychainSyncEnabled(enabled)
      } catch {
        errorController.push(
          error: error, message: String(localized: .settings(.syncServersICloudKeychainOffFailed)))
      }
    }
  }

  var body: some View {
    Form {
      Section {
        Toggle(
          String(localized: .settings(.documentDeleteConfirmationLabel)),
          isOn: $appSettings.documentDeleteConfirmation)
      } footer: {
        Text(.settings(.documentDeleteConfirmationLabelDescription))
      }

      Section {
        Toggle(
          String(localized: .settings(.syncServersICloudKeychain)),
          isOn: Binding(
            get: { connectionManager.isKeychainSyncEnabled },
            set: setKeychainSync)
        )
        .disabled(switchingKeychainSync)
      } footer: {
        Text(.settings(.syncServersICloudKeychainDescription))
      }

      if let biometricName = BiometricLockManager.biometricName {
        Section {
          Toggle(
            String(localized: .settings(.useBiometricLock(biometricName))),
            isOn: $biometricLockManager.isEnabled)
        }
      }

      Section {
        Picker(selection: $appSettings.defaultSortField) {
          ForEach(SortField.allCases, id: \.self) { field in
            Text(field.localizedName(customFields: store.customFields)).tag(field)
          }
        } label: {
          Text(.settings(.defaultSortField))
        }

        Picker(selection: $appSettings.defaultSortOrder) {
          Text(DataModel.SortOrder.ascending.localizedName)
            .tag(DataModel.SortOrder.ascending)
          Text(DataModel.SortOrder.descending.localizedName)
            .tag(DataModel.SortOrder.descending)
        } label: {
          Text(.settings(.defaultSortOrder))
        }

        Picker(selection: $appSettings.defaultSearchMode) {
          ForEach(
            FilterState.SearchMode.selectableCases(
              including: appSettings.defaultSearchMode), id: \.self
          ) { mode in
            Text(mode.localizedName).tag(mode)
          }
        } label: {
          Text(.settings(.defaultSearchModeLabel))
        }
      } header: {
        Text(.app(.filtering))
      } footer: {
        Text(.settings(.defaultSearchModeDescription))
      }

      NavigationLink {
        FilterBarConfigView()
      } label: {
        Text(.settings(.filterConfiguration))
      }

      if let uploadDefaults {
        Section {
          NavigationLink {
            DefaultUploadTagsView(defaults: uploadDefaults)
          } label: {
            let tags = uploadDefaults.tags.compactMap { store.tags[$0] }
            VStack(alignment: .leading, spacing: 8) {
              Text(.settings(.defaultUploadTags))
              if tags.isEmpty {
                Text(.app(.createDocumentNoTags))
                  .foregroundStyle(.secondary)
              } else {
                TagsView(tags: tags)
              }
            }
            .contentShape(Rectangle())
          }
        } header: {
          Text(.settings(.upload))
        } footer: {
          Text(.settings(.defaultUploadTagsDescription))
        }
      }
    }
    .task(id: store.activeServerID) {
      guard uploadDefaults?.serverID != store.activeServerID else { return }
      uploadDefaults = await store.loadUploadDefaults()
    }
    .navigationTitle(Text(.settings(.preferences)))
    .navigationBarTitleDisplayMode(.inline)
  }
}

#Preview("Preferences") {
  PreferencesView()
}
