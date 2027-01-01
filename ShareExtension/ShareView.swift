//
//  ShareView.swift
//  ShareExtension
//
//  Created by Paul Gessinger on 29.04.2024.
//

import AppShared
import AppViews
import Networking
import Persistence
import SwiftUI
import os

struct ShareView: View {
  /// Loads the shared items as files.
  let files: () async throws -> [URL]
  /// Whether the sheet refuses to be swiped away.
  let setLocked: (Bool) -> Void
  let callback: () -> Void

  private enum Phase {
    case loading
    case ready(ShareImportModel)
    case invalidAttachment
    /// Nothing can be saved: the database is not the one the app reads, or the
    /// server's session could not be built.
    case unavailable
  }

  @State private var connectionManager: ConnectionManager
  @State private var store: DocumentStore
  @State private var phase = Phase.loading

  private let stack: AppStack

  @StateObject private var errorController = ErrorController()

  @State private var presentedError: (any DisplayableError)?

  init(
    files: @escaping () async throws -> [URL], setLocked: @escaping (Bool) -> Void,
    callback: @escaping () -> Void
  ) {
    self.files = files
    self.setLocked = setLocked
    self.callback = callback
    // The extension process's `AppStack` (app-group SQLite, WAL). Its registry is
    // never `start()`ed: an extension has no reason to react to connection edits
    // made elsewhere.
    let stack = AppStackHolder.sharedWithInMemoryFallback(context: "Share Extension")
    self.stack = stack
    _connectionManager = State(initialValue: stack.connectionManager)
    _store = State(initialValue: DocumentStore(registry: stack.sessionRegistry))
  }

  // Matched on the error rather than `ConnectionManager`'s `needsAuth` flag:
  // that flag is set through a database write, and this has to be right on the
  // frame the alert is built.
  private func isUnauthorized(_ error: any Error) -> Bool {
    if let request = error as? RequestError, case .unauthorized = request {
      return true
    }
    return false
  }

  /// Activates the store for the active server, then turns the shared items
  /// into drafts.
  private func begin() async {
    guard let stored = connectionManager.storedConnection else {
      Logger.shared.trace("App does not have any active connection")
      return
    }
    guard let queue = stack.importQueue, let activity = stack.importActivity else {
      phase = .unavailable
      return
    }
    do {
      // Building the session's repository applies the first-build cap, a
      // write outside the sync steps, which count themselves.
      try await AppStackHolder.suspension.performBackgroundWork {
        try await store.activate(connection: stored)
      }
    } catch {
      Logger.api.error("Could not build repository for active connection: \(error)")
      phase = .unavailable
      errorController.push(error: error)
      return
    }
    // The elements the edit sheets offer; the form does not wait for them.
    Task { try? await store.sync() }

    do {
      let drafts = try await ImportIntake.createDrafts(
        from: try await files(), origin: .shareExtension, combineImages: false, queue: queue,
        store: store)
      guard !drafts.isEmpty else {
        phase = .invalidAttachment
        return
      }
      phase = .ready(
        ShareImportModel(
          queue: queue, store: store, activity: activity, server: stored,
          drafts: drafts, close: callback))
    } catch {
      Logger.shared.error("Unable to take the shared items: \(error)")
      phase = .invalidAttachment
    }
  }

  private func uploaded(_ id: UUID) {
    Task {
      guard let record = try? await stack.database.pendingImport(id: id)?.record else { return }
      TelemetryService.record(record.uploadedFeature)
      ReviewPrompt.current.recordSignificantEvent()
    }
  }

  @ScaledMetric(relativeTo: .title) private var emojiScale = 50.0

  private var invalidAttachment: some View {
    VStack {
      Text(.app(.shareSheetInvalidAttachmentTitle))
        .font(.title)
        .padding()
      Text("🫣")
        .font(.system(size: emojiScale))

      Text(.app(.shareSheetInvalidAttachmentDetail))
        .multilineTextAlignment(.center)
        .padding(.top)

      LogRecordExportButton()
        .foregroundColor(.white)
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .background {
          RoundedRectangle(cornerRadius: 15)
            .fill(Color.accentColor)
        }
        .padding(.top, 30)
    }
    .padding()
  }

  private func notice(_ text: LocalizedStringResource) -> some View {
    Text(text)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      .padding()
      .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var isLocked: Bool {
    if case .ready(let model) = phase { return model.isUploading }
    return false
  }

  var body: some View {
    Group {
      if connectionManager.connection == nil {
        notice(.app(.shareSheetNotLoggedIn))
      } else {
        switch phase {
        case .loading:
          ProgressView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready(let model):
          ShareImportView(model: model)
        case .invalidAttachment:
          invalidAttachment
        case .unavailable:
          notice(.imports(.intakeUnavailable))
        }
      }
    }
    .environment(store)
    .environmentObject(errorController)
    .environment(connectionManager)
    .environment(\.importQueue, stack.importQueue)
    .serverThemeTint(store.settings.themeColor, fallback: Color(.accent))

    .task {
      await begin()
    }

    .onChange(of: isLocked) { _, locked in
      setLocked(locked)
    }

    .apply {
      if let engine = stack.importEngine {
        $0.onEvent(from: engine.events) { event in
          if case .changed(let id, .accepted) = event { uploaded(id) }
        }
      } else {
        $0
      }
    }

    // Without this the `errorController` above has no subscriber at all and
    // every push is dropped by the PassthroughSubject.
    //
    // The app's toast surface can't be reused: `installToast` renders into a
    // full-screen window inset by the safe area of its *host* view, which is
    // ~0 inside the share sheet, so the toast lands under the Dynamic Island.
    // An alert is positioned by the system.
    .onReceive(errorController.presentations) { presentedError = $0 }
    .alert(
      unwrapping: $presentedError,
      // Resolved with `String(localized:)` rather than handed to `Text` as a
      // `LocalizedStringResource`: in the alert title slot the resource is
      // stringified with its attributes still attached, rendering as
      // `Sign in again{ NSLanguage = en; }`.
      title: { error in
        if isUnauthorized(error) {
          Text(String(localized: .app(.shareSheetNeedsAuthTitle)))
        } else {
          Text(error.message)
        }
      },
      actions: { ErrorAlertActions(for: $0) },
      // An expired login is the one failure the user can act on — but not from
      // here. `NeedsAuthRepository` flips the connection's flag, but the
      // recovery UI lives in the app target, and `NSExtensionContext.open`
      // does nothing from a share extension, so refer them to the app.
      message: { error in
        if isUnauthorized(error) {
          Text(String(localized: .app(.shareSheetNeedsAuthMessage)))
        } else if let details = error.details {
          Text(details)
        }
      }
    )
  }
}
