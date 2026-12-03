import AppShared
import SwiftUI

extension WhatsNewDeck.Card {
  /// The opt-in ask, wherever the app brings it up itself.
  static var telemetry: Self {
    .init(
      icon: "chart.bar",
      title: String(localized: .telemetry(.shareToggle)),
      text: String(localized: .telemetry(.summary)),
      detail: TelemetrySettingsView.explanation)
  }

  /// The same ask, worded for testers reading a beta build's notes.
  static var telemetryBeta: Self {
    .init(
      icon: "chart.bar",
      title: String(localized: .telemetry(.shareToggle)),
      text: String(localized: .telemetry(.betaSummary)),
      detail: TelemetrySettingsView.explanation)
  }
}

extension WhatsNewDeck {
  /// Bundled, because it shows before any server is connected. Its text goes
  /// through the string catalogs, unlike published decks.
  static var onboarding: WhatsNewDeck {
    let blocks: [Block] = [
      .card(
        Card(
          icon: "server.rack",
          title: String(localized: .login(.onboardingServerTitle)),
          text: String(localized: .login(.onboardingServerText)))),
      .card(
        Card(
          icon: "doc.viewfinder",
          title: String(localized: .login(.onboardingScanTitle)),
          text: String(localized: .login(.onboardingScanText)))),
      .card(
        Card(
          icon: "line.3.horizontal.decrease.circle",
          title: String(localized: .login(.onboardingFindTitle)),
          text: String(localized: .login(.onboardingFindText)))),
      .card(
        Card(
          icon: "lock.shield",
          title: String(localized: .login(.onboardingPrivacyTitle)),
          text: String(localized: .login(.onboardingPrivacyText)))),
      .telemetry(.telemetry),
    ]

    return WhatsNewDeck(
      version: "onboarding",
      pages: [
        Page(
          title: String(localized: .login(.onboardingTitle)),
          subtitle: String(localized: .login(.onboardingSubtitle)),
          blocks: blocks)
      ])
  }
}

#Preview {
  WhatsNewDeckView(deck: .onboarding) {}
}
