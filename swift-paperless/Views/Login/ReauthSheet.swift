//
//  ReauthSheet.swift
//  swift-paperless
//
//  Scoped re-authentication sheet for an existing connection. Reuses the
//  existing `CredentialsStageView` and `LoginViewModel.validateCredentials()`
//  flow, which stores nothing. The sheet checks that the sign-in is for the
//  same server and user, and only then `ConnectionManager.reauthenticate`
//  writes the new credentials to the server's keychain item.
//

import AppShared
import AppViews
import Common
import DataModel
import Networking
import Persistence
import SwiftUI
import os

@MainActor
struct ReauthSheet: View {
  let stored: StoredConnection

  @Environment(ConnectionManager.self) private var connectionManager
  @EnvironmentObject private var errorController: ErrorController
  @Environment(\.dismiss) private var dismiss

  @State private var viewModel = LoginViewModel()
  @State private var identityManager = IdentityManager()
  @State private var mismatchMessage: String?

  private func prepopulate() {
    viewModel.setUrl(stored.url)
    viewModel.username = stored.user.username
    viewModel.extraHeaders = stored.extraHeaders
    if let identityName = stored.identity {
      viewModel.selectedIdentity = identityManager.identities.first {
        $0.name == identityName
      }
    }

    // Kick the URL probe so the OIDC client (if any) is initialised before
    // the credentials stage shows the OIDC button.
    viewModel.revalidateUrl(immediate: true)
  }

  private func handleSuccess(_ login: ValidatedLogin) {
    // Who signed in is checked before anything is written: a different URL or
    // user must leave the keychain untouched.
    let newStored = login.stored
    let matches =
      ServerKeychain.key(for: newStored) == ServerKeychain.key(for: stored)

    if !matches {
      Logger.api.warning(
        "Re-auth identity mismatch: url \(stored.url) -> \(newStored.url), username \(stored.user.username) -> \(newStored.user.username)"
      )
      mismatchMessage = String(localized: .app(.reauthIdentityMismatch))
      // Do not clear the needs-auth flag — the user must remove and re-add
      // the server explicitly to change identity.
      return
    }

    do {
      try connectionManager.reauthenticate(stored.id, with: login)
    } catch {
      Logger.api.error("Storing the re-authentication failed: \(error)")
      errorController.push(error: error)
      return
    }
    Logger.api.info(
      "Re-auth succeeded for connection \(stored.id, privacy: .private(mask: .hash))")
    connectionManager.cancelReauthRequest()
    // Trigger a connection refresh so the app shell rebuilds ApiRepository
    // with the now-fresh token. The init-time header probe runs again with
    // valid auth, picking up backendVersion and the real apiVersion (rather
    // than whatever the iteration probe inferred from the bad-token session
    // — which is unauth-correct but missing backendVersion, so
    // supports(feature:) is conservatively false until this fires).
    connectionManager.setActiveConnection(id: stored.id, animated: false)
    dismiss()
  }

  var body: some View {
    NavigationStack {
      CredentialsStageView(onSuccess: handleSuccess) {
        ReauthPreamble(stored: stored, mismatchMessage: mismatchMessage)
      }
      .navigationTitle(Text(.app(.reauthSheetTitle)))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          CancelIconButton()
        }
      }
      .environment(viewModel)
      .environment(identityManager)
    }
    .task(id: stored.id) { prepopulate() }
  }
}

private struct ReauthPreamble: View {
  let stored: StoredConnection
  let mismatchMessage: String?

  var body: some View {
    CustomSection {
      VStack {
        if let mismatchMessage {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(.red)
            Text(mismatchMessage)
              .font(.footnote)
            Spacer(minLength: 0)
          }
          .padding(.vertical, 8)
        }

        VStack(alignment: .leading, spacing: 6) {
          Text(.app(.reauthSheetSubtitle))
            .font(.footnote)
            .foregroundStyle(.secondary)
          Text(stored.label)
            .font(.footnote.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .padding(.vertical)
    }
  }
}

// MARK: - Previews

#Preview("Reauth") {
  @Previewable @State var connectionManager = ConnectionManager(
    database: try! Database.inMemory(), previewMode: true)
  @Previewable @StateObject var errorController = ErrorController()

  let stored = StoredConnection(
    url: URL(string: "https://paperless.example.com")!,
    extraHeaders: [],
    user: User(id: 1, isSuperUser: false, username: "admin"),
    friendlyName: "Home Server"
  )

  ReauthSheet(stored: stored)
    .environment(connectionManager)
    .environmentObject(errorController)
}
