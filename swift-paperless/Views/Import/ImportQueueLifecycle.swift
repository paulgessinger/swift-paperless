//
//  ImportQueueLifecycle.swift
//  swift-paperless
//

import AppShared
import AppViews
import Persistence
import SwiftUI
import Toasts

/// Drives the import queue from the app's lifecycle and puts it into the
/// environment.
///
/// The queue is resumed at launch, on the return to the foreground, when the
/// network route changes and after a sign-in: the moments a queued upload may
/// have become possible. The activity model is told the active server's tasks,
/// which the store already polls.
struct ImportQueueLifecycle: ViewModifier {
  let stack: AppStack
  let store: DocumentStore?

  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.presentToast) private var presentToast

  private func resume() {
    guard let queue = stack.importQueue else { return }
    Task { await queue.resume() }
  }

  /// Says that an upload failed, with a way to try again.
  private func presentFailure(of id: UUID) {
    Task {
      guard let queue = stack.importQueue,
        let pending = try? await stack.database.pendingImport(id: id)
      else { return }
      presentToast(
        ToastValue(
          icon: Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange),
          message: String(localized: .imports(.toastUploadFailed(pending.displayTitle))),
          button: ToastButton(
            title: String(localized: .imports(.actionRetry)), color: .accentColor,
            action: { Task { try? await queue.retry(id) } }),
          duration: 5.0))
    }
  }

  private func handle(_ event: ImportUploadEngine.Event) {
    if case .changed(let id, let state) = event, state == .failed || state == .rejected {
      presentFailure(of: id)
    }
    guard case .changed(let id, .accepted) = event else { return }
    // The server has a new task; the poller's idle interval is a minute.
    store?.startTaskPolling()
    Task {
      guard let record = try? await stack.database.pendingImport(id: id)?.record else { return }
      TelemetryService.record(record.uploadedFeature)
      ReviewPrompt.current.recordSignificantEvent()
    }
  }

  func body(content: Content) -> some View {
    content
      .environment(stack.importActivity)
      .environment(\.importQueue, stack.importQueue)
      .task {
        stack.importActivity?.start()
        resume()
      }
      .onChange(of: scenePhase) { _, phase in
        guard phase == .active else { return }
        Task {
          // The Share Extension's rows are not in this process's observation.
          await stack.importActivity?.refresh()
          await stack.importQueue?.resume()
        }
      }
      .onChange(of: stack.networkMonitor.routeChangeCount) { resume() }
      .onChange(of: stack.networkMonitor.isOnline) { _, online in
        if online { resume() }
      }
      .onChange(of: stack.connectionManager.needsAuthIds) { old, new in
        if !old.subtracting(new).isEmpty { resume() }
      }
      .onChange(of: store?.tasks, initial: true) { _, tasks in
        guard let serverID = store?.activeServerID else { return }
        stack.importActivity?.setTasks(tasks ?? [], serverID: serverID)
      }
      .onChange(of: store?.activeServerID) { old, _ in
        // Only the active server's tasks are polled.
        if let old { stack.importActivity?.setTasks([], serverID: old) }
      }
      .apply {
        if let engine = stack.importEngine {
          $0.onEvent(from: engine.events, perform: handle)
        } else {
          $0
        }
      }
  }
}
