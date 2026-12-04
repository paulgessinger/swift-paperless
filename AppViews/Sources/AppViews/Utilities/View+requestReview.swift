//
//  View+requestReview.swift
//  AppViews
//

import AppShared
import StoreKit
import SwiftUI

extension View {
  /// Asks for an App Store review when `trigger` changes and ``ReviewPrompt``
  /// allows it. Waits ``RequestReviewModifier/delay`` first so the prompt
  /// doesn't land mid-transition, and does nothing in an app extension.
  public func requestReviewIfAppropriate(
    trigger: some Equatable, policy: ReviewPrompt = .current
  ) -> some View {
    modifier(RequestReviewModifier(trigger: trigger, policy: policy))
  }
}

struct RequestReviewModifier<Trigger: Equatable>: ViewModifier {
  static var delay: Duration { .seconds(1.5) }

  let trigger: Trigger
  let policy: ReviewPrompt

  @Environment(\.requestReview) private var requestReview
  @State private var pending: Task<Void, Never>?

  private static var isAppExtension: Bool {
    Bundle.main.bundleURL.pathExtension == "appex"
  }

  func body(content: Content) -> some View {
    content
      .onChange(of: trigger) {
        guard !Self.isAppExtension, pending == nil, policy.shouldRequestReview() else { return }
        pending = Task {
          defer { pending = nil }
          try? await Task.sleep(for: Self.delay)
          guard !Task.isCancelled, policy.shouldRequestReview() else { return }
          policy.markRequested()
          requestReview()
        }
      }
      .onDisappear {
        pending?.cancel()
        pending = nil
      }
  }
}
