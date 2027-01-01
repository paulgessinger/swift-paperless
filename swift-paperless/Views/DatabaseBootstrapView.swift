//
//  DatabaseBootstrapView.swift
//  swift-paperless
//

import AppShared
import AppViews
import Common
import Persistence
import SwiftUI
import os

/// Drives the at-launch construction of the process's ``AppStack`` via
/// `AppStackHolder`, and owns the hard-fail UI with a retry.
@MainActor
@Observable
final class DatabaseBootstrap {
  enum Outcome {
    case ready(AppStack)
    case failed(any Error)
  }

  private(set) var outcome: Outcome

  init() {
    outcome = Self.attempt()
  }

  func retry() {
    Logger.shared.notice("Retrying database bootstrap")
    // The cached stack failed or points at a wiped file, so build a new one.
    AppStackHolder.reset()
    outcome = Self.attempt()
  }

  private static func attempt() -> Outcome {
    do {
      return .ready(try AppStackHolder.shared())
    } catch {
      Logger.shared.fault("Database bootstrap failed: \(error)")
      return .failed(error)
    }
  }
}

struct DatabaseBootstrapView: View {
  @Bindable var bootstrap: DatabaseBootstrap

  var body: some View {
    switch bootstrap.outcome {
    case .ready(let stack):
      MainView(stack: stack)
    case .failed(DatabaseError.schemaMismatch(let unknownMigrations)):
      SchemaMismatchView(unknownMigrations: unknownMigrations) { bootstrap.retry() }
    case .failed(let error):
      DatabaseFailureView(error: error) { bootstrap.retry() }
    }
  }
}

/// Asks a developer what to do with a database whose schema is not this build's.
/// Only DEBUG builds get here, so the text is not localized.
struct SchemaMismatchView: View {
  let unknownMigrations: [String]
  let onResolved: () -> Void

  @State private var wipeError: String?

  var body: some View {
    VStack(spacing: 20) {
      Image(systemName: "ladybug.fill")
        .font(.system(size: 56))
        .foregroundStyle(.orange)
      Text(verbatim: "Database schema mismatch")
        .font(.title2)
      Text(
        verbatim: unknownMigrations.isEmpty
          ? "A migration this database already has was changed."
          : "This database has migrations this build doesn't know:"
      )
      .multilineTextAlignment(.center)
      if !unknownMigrations.isEmpty {
        Text(verbatim: unknownMigrations.joined(separator: "\n"))
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }
      Text(
        verbatim:
          "Opening it as is works if the difference is only additive. Erasing removes all servers and cached data."
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)

      VStack(spacing: 16) {
        Button {
          AppStackHolder.acceptsSchemaMismatch = true
          onResolved()
        } label: {
          Text(verbatim: "Open as is")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)

        Button(role: .destructive, action: erase) {
          Text(verbatim: "Erase database")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
      }
      .controlSize(.large)
      .padding(.horizontal, 24)

      if let wipeError {
        Text(verbatim: wipeError)
          .font(.caption)
          .foregroundStyle(.red)
      }
    }
    .padding()
  }

  private func erase() {
    do {
      try Database.wipe()
      onResolved()
    } catch {
      Logger.shared.error("Wipe database failed: \(error)")
      wipeError = error.localizedDescription
    }
  }
}

/// Full-screen UI when ``DatabaseBootstrap`` cannot open the on-disk database.
struct DatabaseFailureView: View {
  let error: any Error
  let onRetry: () -> Void

  @State private var showLogs = false
  @State private var showWipeConfirmation = false
  @State private var wipeError: String?

  private var title: String {
    String(localized: .persistence(.databaseBootstrapFailureTitle))
  }

  private var detail: String {
    if let displayable = error as? any DisplayableError,
      let details = displayable.details
    {
      return details
    }
    if let localized = error as? any LocalizedError {
      if let reason = localized.failureReason, let description = localized.errorDescription {
        return "\(description) \(reason)"
      }
      return localized.errorDescription ?? error.localizedDescription
    }
    return error.localizedDescription
  }

  var body: some View {
    VStack(spacing: 20) {
      Image(systemName: "externaldrive.badge.exclamationmark")
        .font(.system(size: 56))
        .foregroundStyle(.orange)
      Text(title)
        .font(.title2)
        .multilineTextAlignment(.center)
      Text(detail)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal)
        .textSelection(.enabled)

      VStack(spacing: 16) {
        Button(action: onRetry) {
          Text(.persistence(.databaseBootstrapFailureRetry))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)

        Button {
          showLogs = true
        } label: {
          Label(
            String(localized: .persistence(.databaseBootstrapFailureViewLogs)),
            systemImage: "text.word.spacing"
          )
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)

        Button(role: .destructive) {
          showWipeConfirmation = true
        } label: {
          Label(
            String(localized: .persistence(.databaseBootstrapFailureWipe)),
            systemImage: "trash"
          )
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .tint(.red)
        .confirmationDialog(
          String(localized: .persistence(.databaseBootstrapFailureWipeConfirmTitle)),
          isPresented: $showWipeConfirmation,
          titleVisibility: .visible
        ) {
          Button(
            String(localized: .persistence(.databaseBootstrapFailureWipeConfirmAction)),
            role: .destructive
          ) {
            wipeDatabase()
          }
          Button(String(localized: .app(.cancel)), role: .cancel) {}
        } message: {
          Text(.persistence(.databaseBootstrapFailureWipeConfirmMessage))
        }
      }
      .padding(.horizontal, 24)
      .padding(.top, 8)

      if let wipeError {
        Text(wipeError)
          .font(.caption)
          .foregroundStyle(.red)
          .multilineTextAlignment(.center)
          .padding(.horizontal)
      }
    }
    .padding()
    .sheet(isPresented: $showLogs) {
      NavigationStack {
        LogView()
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              Button(role: .cancel) {
                showLogs = false
              } label: {
                Label(String(localized: .app(.cancel)), systemImage: "xmark")
              }
              .labelStyle(.iconOnly)
            }
          }
      }
    }
  }

  private func wipeDatabase() {
    do {
      try Database.wipe()
      wipeError = nil
      onRetry()
    } catch {
      Logger.shared.error("Wipe database failed: \(error)")
      wipeError =
        "\(String(localized: .persistence(.databaseBootstrapFailureWipeFailed))) \(error.localizedDescription)"
    }
  }
}

// - MARK: Previews

// `DatabaseFailureView` is only reachable when the on-disk database can't be
// opened, so these previews are the practical way to look at it. Each error
// case renders a different detail block, and the retry/wipe buttons are inert
// here — `wipeDatabase()` runs for real, so drive that on a simulator instead.
/// Stands in for the SQLite errors GRDB surfaces as the `underlying` of a
/// ``DatabaseError``.
private func previewSQLiteError(
  _ code: Int = 11,
  _ message: String = "database disk image is malformed"
) -> any Error {
  NSError(domain: "SQLite", code: code, userInfo: [NSLocalizedDescriptionKey: message])
}

#Preview("Open failed") {
  DatabaseFailureView(
    error: DatabaseError.openFailed(
      path: "/private/var/mobile/Containers/Shared/AppGroup/…/swift-paperless.sqlite",
      underlying: previewSQLiteError())
  ) {}
}

#Preview("Migration failed") {
  DatabaseFailureView(
    error: DatabaseError.migrationFailed(underlying: previewSQLiteError())
  ) {}
}

#Preview("Schema mismatch") {
  SchemaMismatchView(unknownMigrations: ["v28_create_upload_queue"]) {}
}

#Preview("App group unavailable") {
  DatabaseFailureView(
    error: DatabaseError.appGroupUnavailable(identifier: AppGroup.identifier)
  ) {}
}

// The detail block is `.textSelection(.enabled)` and unbounded, so a verbose
// underlying error is the case most likely to push the buttons off-screen.
#Preview("Long detail") {
  DatabaseFailureView(
    error: DatabaseError.operationFailed(
      operation: "upsertConnection",
      underlying: previewSQLiteError(
        19,
        """
        FOREIGN KEY constraint failed - while executing `INSERT OR REPLACE \
        INTO server (id, url, friendly_name, identity, user, extra_headers, \
        needs_auth) VALUES (?,?,?,?,?,?,?)`
        """))
  ) {}
}

// A non-DatabaseError, to exercise the LocalizedError and plain-Error fallbacks
// in `detail`.
#Preview("Unknown error") {
  DatabaseFailureView(error: CocoaError(.fileNoSuchFile)) {}
}
