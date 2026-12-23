//
//  LogoutConfirmation.swift
//  AppViews
//

import AppShared
import SwiftUI

extension View {
  /// Asks before logging out of the active server, which removes it, and says
  /// how many of its documents exist only on this device and would go too.
  ///
  /// - Parameters:
  ///   - isRequested: set to `true` to ask; reset once the question is shown.
  ///   - reviewImports: shows the pending imports, for a look before they go.
  public func logoutConfirmation(
    isRequested: Binding<Bool>, animated: Bool, reviewImports: @escaping () -> Void
  ) -> some View {
    modifier(
      LogoutConfirmation(
        isRequested: isRequested, animated: animated, reviewImports: reviewImports))
  }
}

private struct LogoutConfirmation: ViewModifier {
  @Binding var isRequested: Bool
  let animated: Bool
  let reviewImports: () -> Void

  @Environment(ConnectionManager.self) private var connectionManager
  @Environment(ImportActivityModel.self) private var activity: ImportActivityModel?
  @EnvironmentObject private var errorController: ErrorController

  @State private var isPresented = false

  /// The active server's imports that exist only on this device.
  private var unsentImports: Int {
    guard let id = connectionManager.activeConnectionId else { return 0 }
    return activity?.unsentCount(serverID: id) ?? 0
  }

  private var title: String {
    if unsentImports > 0, let server = connectionManager.storedConnection {
      String(localized: .imports(.removeServerTitle(server.label)))
    } else {
      String(localized: .app(.confirmationPromptTitle))
    }
  }

  func body(content: Content) -> some View {
    content
      .onChange(of: isRequested) { _, requested in
        guard requested else { return }
        Task {
          defer { isRequested = false }
          do {
            // What the Share Extension saved is not observed.
            try await activity?.refresh()
            isPresented = true
          } catch {
            // Without the count the question could leave out what is deleted.
            errorController.push(error: error)
          }
        }
      }
      .confirmationDialog(title, isPresented: $isPresented, titleVisibility: .visible) {
        if unsentImports > 0 {
          Button(
            String(localized: .imports(.removeServerConfirm(unsentImports))), role: .destructive
          ) {
            connectionManager.logout(animated: animated)
          }
          Button(String(localized: .imports(.removeServerReview)), action: reviewImports)
        } else {
          Button(String(localized: .app(.logout)), role: .destructive) {
            connectionManager.logout(animated: animated)
          }
        }
        Button(String(localized: .app(.cancel)), role: .cancel) {}
      } message: {
        if unsentImports > 0 {
          Text(String(localized: .imports(.removeServerMessage(unsentImports))))
        }
      }
  }
}
