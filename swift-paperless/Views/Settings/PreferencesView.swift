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

  @State private var uploadDefaults: UploadDefaults?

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
          isOn: $appSettings.syncServersWithICloudKeychain)
      } footer: {
        Text(.settings(.syncServersICloudKeychainDescription))
      }
      // Applies the change at once: off copies synced servers to this device,
      // on shares them and adds servers from other devices.
      .onChange(of: appSettings.syncServersWithICloudKeychain) {
        connectionManager.syncWithKeychain()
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
