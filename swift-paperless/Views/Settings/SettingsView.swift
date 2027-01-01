//
//  SettingsView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 23.04.23.
//

import AppShared
import AppViews
import Networking
import Persistence
import SwiftUI
import os

// MARK: - Settings View

struct SettingsView: View {
  @Environment(DocumentStore.self) private var store
  @Environment(ConnectionManager.self) private var connectionManager
  @EnvironmentObject private var errorController: ErrorController
  @Environment(\.openURL) private var openURL
  @Environment(\.dismiss) private var dismiss
  @Environment(NetworkMonitor.self) private var networkMonitor: NetworkMonitor?

  @State private var feedbackMailRequest: FeedbackMailRequest?
  @State private var showLoginSheet: Bool = false
  /// Uploads, to review the imports a server's removal would delete.
  @State private var showUploads = false
  @State var identityManager = IdentityManager()

  private func checked(_ fn: @escaping () async throws -> Void) async {
    do {
      try await fn()
    } catch {
      errorController.push(error: error)
    }
  }

  private func openBugReportLink() {
    Task {
      let appVersion = AppSettings.shared.currentAppVersion?.description

      var url = URL(string: "https://github.com/paulgessinger/swift-paperless/issues/new")!

      var queryItems = [
        URLQueryItem(name: "template", value: "bug_report.yml"),
        URLQueryItem(name: "app_version", value: appVersion),
      ]

      if let backendVersion = connectionManager.storedConnection?.knownVersions?.backendVersion {
        queryItems.append(
          URLQueryItem(name: "backend_version", value: backendVersion.description))
      }

      url = url.appending(queryItems: queryItems)

      openURL(url)
    }
  }

  private var organizationSection: some View {
    Section(String(localized: .settings(.organization))) {
      NavigationLink {
        ManageView<TagManager>()
          .navigationTitle(Text(.app(.tags)))
      } label: {
        Label(String(localized: .app(.tags)), systemImage: "tag.fill")
      }

      NavigationLink {
        ManageView<CorrespondentManager>()
          .navigationTitle(Text(.app(.correspondents)))
      } label: {
        Label(String(localized: .app(.correspondents)), systemImage: "person.fill")
      }

      NavigationLink {
        ManageView<DocumentTypeManager>()
          .navigationTitle(Text(.app(.documentTypes)))
      } label: {
        Label(String(localized: .app(.documentTypes)), systemImage: "doc.fill")
      }

      NavigationLink {
        ManageView<SavedViewManager>()
          .navigationTitle(Text(.app(.savedViews)))
      } label: {
        Label(
          String(localized: .app(.savedViews)),
          systemImage: "line.3.horizontal.decrease.circle.fill")
      }

      NavigationLink {
        ManageView<StoragePathManager>()
          .navigationTitle(Text(.app(.storagePaths)))
      } label: {
        Label(String(localized: .app(.storagePaths)), systemImage: "archivebox.fill")
      }

      if store.repository.supports(feature: .customFieldEditing) {
        NavigationLink {
          // A select field's options are saved as a whole, so an edit must not
          // start from outdated ones.
          LoadFirstView(failureTitle: .customFields(.fieldsUnavailable)) {
            try await store.syncElements()
          } content: {
            ManageView<CustomFieldManager>()
          }
          .navigationTitle(Text(.app(.customFields)))
        } label: {
          Label(
            String(localized: .app(.customFields)),
            systemImage: "list.bullet.rectangle.portrait.fill")
        }
      }

      NavigationLink {
        TrashView()
      } label: {
        Label(String(localized: .settings(.trashTitle)), systemImage: "trash.fill")
      }
    }
    .task {
      await checked { try await store.sync() }
    }
  }

  private var detailSection: some View {
    Section(String(localized: .settings(.detailsTitle))) {
      if AppFeatures.enabled(.tipJar) {
        NavigationLink {
          TipJarView()
        } label: {
          Label(localized: .settings(.tipJarTitle), systemImage: "heart.fill")
            .labelStyle(.iconTint(.red))
        }
      }

      if AppFeatures.enabled(.telemetry) {
        NavigationLink {
          TelemetrySettingsView()
        } label: {
          Label {
            Text(.telemetry(.title))
          } icon: {
            Image(systemName: "chart.bar.fill")
          }
        }
      }

      Button {
        openURL(ReviewPrompt.writeReviewURL)
      } label: {
        Label {
          Text(.settings(.rateOnAppStore))
            .tint(.primary)
        } icon: {
          Image(systemName: "star.fill")
        }
      }

      NavigationLink {
        LibrariesView()
      } label: {
        Label(String(localized: .settings(.detailsLibraries)), systemImage: "books.vertical.fill")
      }

      Button {
        openURL(URL(string: "https://github.com/paulgessinger/swift-paperless/")!)
      } label: {
        Label {
          Text(.settings(.detailsSourceCode))
            .tint(.primary)
        } icon: {
          Image(systemName: "terminal.fill")
        }
      }

      NavigationLink {
        PrivacyView()
      } label: {
        Label(String(localized: .settings(.detailsPrivacy)), systemImage: "hand.raised.fill")
      }

      #if canImport(MessageUI)
        if FeedbackMail.canSendMail {
          LogRecordExportButton {
            (state: LogRecordExportButton.LogState, export: @escaping () -> Void) in
            switch state {
            case .none:
              Button {
                export()
              } label: {
                Label {
                  Text(.settings(.detailsFeedback))
                    .accentColor(.primary)
                } icon: {
                  Image(systemName: "paperplane.fill")
                }
              }

            case .loading:
              LogRecordExportButton.loadingView()

            case .loaded:
              Label(
                String(localized: .settings(.feedbackDone)), systemImage: "checkmark.circle.fill"
              )
              .accentColor(.primary)

            case .error(let error):
              Label(error.localizedDescription, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
            }
          } change: { state in
            switch state {
            case .loaded(let logs):
              feedbackMailRequest = FeedbackMailRequest(
                logFileURL: logs, connectionManager: connectionManager)
            default:
              break
            }
          }
        }
      #endif

      NavigationLink {
        ReleaseNotesView()
      } label: {
        Label(localized: .settings(.releaseNotesLabel), systemImage: "newspaper.fill")
      }
    }
  }

  var advancedSection: some View {
    Section(String(localized: .settings(.advanced))) {

      NavigationLink {
        LogoChangeView()
      } label: {
        Label(localized: .settings(.logoChangeTitle), systemImage: "leaf.fill")
      }

      NavigationLink {
        TasksView()
      } label: {
        Label(localized: .tasks(.title), systemImage: "checklist")
      }

      NavigationLink {
        DebugMenuView()
      } label: {
        Label(localized: .settings(.debugMenu), systemImage: "ladybug.fill")
      }

      Button {
        openBugReportLink()
      } label: {
        Label {
          Text(.settings(.reportBug))
            .accentColor(.primary)
        } icon: {
          Image(systemName: "exclamationmark.bubble.fill")
        }
      }

      NavigationLink {
        TLSListView(identityManager: identityManager)
      } label: {
        Label(localized: .settings(.identities), systemImage: "lock.fill")
      }
    }
  }

  var body: some View {
    NavigationStack {
      Form {
        ConnectionsView(
          connectionManager: connectionManager,
          showLoginSheet: $showLoginSheet,
          reviewImports: { showUploads = true })

        Section(String(localized: .settings(.preferences))) {
          NavigationLink {
            PreferencesView()
          } label: {
            Label(String(localized: .settings(.preferences)), systemImage: "dial.low.fill")
          }
        }

        organizationSection

        advancedSection

        detailSection
      }

      #if canImport(MessageUI)
        .feedbackMailSheet(item: $feedbackMailRequest)
      #endif

      .sheet(isPresented: $showUploads) {
        UploadsView()
      }

      .sheet(isPresented: $showLoginSheet) {
        LoginView(connectionManager: connectionManager, initial: false)
          .environmentObject(errorController)
          // A half-entered server shouldn't vanish on a stray swipe; Cancel closes it.
          .interactiveDismissDisabled()
      }

      // MainView also presents this, but it cannot while the settings sheet is
      // up — a view presents at most one sheet at a time. Settings is the
      // active presenter here, so the re-auth request it raises is presented
      // from here instead (MainView's copy stands down while showSettings).
      .sheet(
        isPresented: Binding(
          get: { connectionManager.reauthRequested != nil },
          set: { presented in
            if !presented { connectionManager.cancelReauthRequest() }
          })
      ) {
        if let id = connectionManager.reauthRequested,
          let stored = connectionManager.connections[id]
        {
          ReauthSheet(stored: stored)
            .environment(connectionManager)
            .environmentObject(errorController)
            .environment(networkMonitor)
        }
      }

      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          CancelIconButton()
        }
      }

      .navigationTitle(Text(.settings(.title)))
      .navigationBarTitleDisplayMode(.large)
    }
  }
}

#Preview("SettingsView") {
  @Previewable @State var store = DocumentStore.preview()
  @Previewable @StateObject var errorController = ErrorController()
  @Previewable @State var connectionManager = ConnectionManager(
    database: try! Database.inMemory())

  VStack {
  }
  .sheet(isPresented: .constant(true)) {
    SettingsView()
      .environment(store)
      .environment(connectionManager)
  }
}
