//
//  LoadFirstView.swift
//  AppViews
//

import AppShared
import SwiftUI

/// Runs `load` once and shows `content` only after it succeeded. For content that
/// must not start from outdated data.
public struct LoadFirstView<Content: View>: View {
  private enum Phase {
    case loading
    case failed(message: String)
    case loaded
  }

  @EnvironmentObject private var errorController: ErrorController

  @State private var phase = Phase.loading
  @State private var attempt = 0

  private let failureTitle: LocalizedStringResource
  private let load: () async throws -> Void
  private let content: () -> Content

  public init(
    failureTitle: LocalizedStringResource,
    load: @escaping () async throws -> Void,
    @ViewBuilder content: @escaping () -> Content
  ) {
    self.failureTitle = failureTitle
    self.load = load
    self.content = content
  }

  private func run() async {
    // The task also runs when the view reappears.
    guard case .loading = phase else { return }
    do {
      try await load()
      phase = .loaded
    } catch {
      // Left before it finished: starts over when the view reappears.
      guard !Task.isCancelled else { return }
      phase = .failed(message: errorController.describe(error))
    }
  }

  public var body: some View {
    Group {
      switch phase {
      case .loading:
        ProgressView()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      case .failed(let message):
        ContentUnavailableView {
          Label {
            Text(failureTitle)
          } icon: {
            Image(systemName: "exclamationmark.triangle")
          }
        } description: {
          Text(message)
        } actions: {
          Button(String(localized: .app(.documentListRetry))) {
            phase = .loading
            attempt += 1
          }
          .buttonStyle(.bordered)
        }
      case .loaded:
        content()
      }
    }
    .background(Color(.systemGroupedBackground))
    .navigationBarTitleDisplayMode(.large)
    .task(id: attempt) { await run() }
  }
}
