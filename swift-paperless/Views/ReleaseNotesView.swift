//
//  ReleaseNotesView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 18.05.2024.
//

import AppShared
import AppViews
import Common
import Foundation
import MarkdownUI
import SwiftUI
import os

private struct ReleaseNotesError: LocalizedError {
  @MainActor
  init(version: AppVersion?) {
    errorDescription = String(
      localized: .app(.releaseNotesLoadError(version?.description ?? "(?)")))
  }

  var errorDescription: String?
}

@MainActor
@Observable
class ReleaseNotesViewModel {
  var showReleaseNotes = false

  enum Status: Equatable {
    case none
    case content(MarkdownContent)
    case error(any Error)

    static func == (lhs: Status, rhs: Status) -> Bool {
      switch (lhs, rhs) {
      case (.none, .none): true
      case (.content(let a), .content(let b)): a == b
      case (.error, .error): true
      default: false
      }
    }
  }

  private(set) var status: Status = .none

  /// Builds published for the current version that are newer than the running
  /// one, and are therefore deliberately left out of the list. Only ever set on
  /// the TestFlight/debug code path.
  struct HiddenNewerBuilds: Equatable {
    let count: Int
    let latest: UInt
  }

  private(set) var hiddenNewerBuilds: HiddenNewerBuilds?

  /// The version's What's New deck, shown before the release notes when one is
  /// published.
  private(set) var deck: WhatsNewDeck?

  let appVersion: AppVersion?
  let appConfiguration: AppConfiguration?

  init(version: AppVersion? = nil, appConfiguration: AppConfiguration? = nil) {
    appVersion = version ?? AppSettings.shared.currentAppVersion
    self.appConfiguration = appConfiguration ?? Bundle.main.appConfiguration

    Task { @MainActor in
      let last = AppSettings.shared.lastAppVersion
      switch (last, appVersion) {
      case (.none, .none), (.some(_), .none):
        // Current is somehow nil, not sure what to do
        break
      case (.none, .some(let current)):
        // Last is nil but have current, probably initial install
        await show(current, after: last)
      case (.some(let last), .some(let current)):
        if current != last {
          await show(current, after: last)
        }
      }
    }
  }

  private func show(_ current: AppVersion, after last: AppVersion?) async {
    // A new build of the same version only gets its build notes.
    if last?.version != current.version {
      deck = await WhatsNewDeck.published(for: current.version)
    }
    showReleaseNotes = true
  }

  /// App Store builds are done after the deck; the others go on to their build
  /// notes.
  func finishDeck() {
    if appConfiguration == .AppStore {
      showReleaseNotes = false
    } else {
      withAnimation { deck = nil }
    }
  }

  static let githubUrl = #URL("https://api.github.com")
  static let githubRepo = "paulgessinger/swift-paperless"
  static let githubIssuesBaseUrl = "https://github.com/paulgessinger/swift-paperless/issues"
  static let githubApiToken: String? = nil  // Set your GitHub token here for higher API rate limits

  private struct Release: Codable {
    let name: String
    let body: String
    let tag_name: String
    let prerelease: Bool
    let published_at: String
    let html_url: String

    // GitHub sends `null` for `name` and `body` on releases published without a
    // title or release notes, which would otherwise fail the whole array decode.
    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      tag_name = try container.decode(String.self, forKey: .tag_name)
      name = try container.decodeIfPresent(String.self, forKey: .name) ?? tag_name
      body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
      prerelease = try container.decode(Bool.self, forKey: .prerelease)
      published_at = try container.decode(String.self, forKey: .published_at)
      html_url = try container.decode(String.self, forKey: .html_url)
    }
  }

  private struct ReleasesCache: Codable {
    let etag: String
    let releases: [Release]
  }

  private static var cachedReleasesURL: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("github_releases.json")
  }

  private func convertIssueReferencesToLinks(_ text: String) -> String {
    var result = text

    // Convert standalone GitHub issue URLs to markdown links
    // Only if not already in a markdown link format [text](url)
    let urlRegex = /https:\/\/github\.com\/([\w\-]+)\/([\w\-]+)\/issues\/(\d+)/
    // Process matches in reverse to maintain correct string indices
    let urlMatches = Array(result.matches(of: urlRegex).reversed())
    for match in urlMatches {
      // Check if already in a markdown link by looking at preceding characters
      let matchStart = match.range.lowerBound
      let isPrecededByMarkdownLink =
        matchStart >= result.index(result.startIndex, offsetBy: 2)
        && result[result.index(matchStart, offsetBy: -2)..<matchStart] == "]("

      guard !isPrecededByMarkdownLink else { continue }

      // Only process URLs that match our repository
      let owner = match.1
      let repo = match.2
      let issueNumber = match.3
      if "\(owner)/\(repo)" == Self.githubRepo {
        let url = result[match.range]
        let markdownLink = "[#\(issueNumber)](\(url))"
        result.replaceSubrange(match.range, with: markdownLink)
      }
    }

    // Convert standalone #NUMBER references to markdown links
    // Only if not already in a markdown link format [text](#NUMBER) or [#NUMBER]
    let issueRegex = /#(\d+)\b/
    // Process matches in reverse to maintain correct string indices
    let issueMatches = Array(result.matches(of: issueRegex).reversed())
    for match in issueMatches {
      let matchStart = match.range.lowerBound

      // Check if preceded by ]( or [
      let isPrecededByMarkdownLink =
        matchStart >= result.index(result.startIndex, offsetBy: 2)
        && result[result.index(matchStart, offsetBy: -2)..<matchStart] == "]("
      let isPrecededByBracket =
        matchStart >= result.index(result.startIndex, offsetBy: 1)
        && result[result.index(matchStart, offsetBy: -1)..<matchStart] == "["

      guard !isPrecededByMarkdownLink && !isPrecededByBracket else { continue }

      let issueNumber = match.1
      let markdownLink = "[#\(issueNumber)](\(Self.githubIssuesBaseUrl)/\(issueNumber))"
      result.replaceSubrange(match.range, with: markdownLink)
    }

    return result
  }

  private func fetchAllReleases() async throws -> [Release] {
    guard
      let url = URL(
        string: "\(Self.githubUrl)/repos/\(Self.githubRepo)/releases?per_page=250"
      )
    else {
      throw ReleaseNotesError(version: appVersion)
    }

    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 30

    let existingCache = try? JSONDecoder().decode(
      ReleasesCache.self, from: Data(contentsOf: Self.cachedReleasesURL))

    if let etag = existingCache?.etag {
      request.setValue(etag, forHTTPHeaderField: "If-None-Match")
      Logger.shared.debug("Sending If-None-Match: \(etag)")
    }

    if let token = Self.githubApiToken {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    Logger.shared.debug("Fetching GitHub releases from \(url, privacy: .public)")

    do {
      let (data, response) = try await URLSession.shared.getData(for: request)
      guard let httpResponse = response as? HTTPURLResponse else {
        throw ReleaseNotesError(version: appVersion)
      }

      switch httpResponse.status {
      case .ok:
        let releases = try JSONDecoder().decode([Release].self, from: data)
        if let etag = httpResponse.value(forHTTPHeaderField: "ETag") {
          let cache = ReleasesCache(etag: etag, releases: releases)
          try? JSONEncoder().encode(cache).write(to: Self.cachedReleasesURL)
          Logger.shared.debug("Stored new ETag: \(etag)")
        }
        return releases
      case .notModified:
        Logger.shared.debug("GitHub returned 304, using disk-cached releases")
        guard let cached = existingCache?.releases else {
          throw ReleaseNotesError(version: appVersion)
        }
        return cached
      default:
        throw ReleaseNotesError(version: appVersion)
      }
    } catch {
      Logger.shared.error("Error fetching GitHub releases: \(error)")
      throw error
    }
  }

  private func loadAppStoreReleaseNotes(for version: AppVersion) async throws {
    let releases = try await fetchAllReleases()

    let matchingReleases =
      releases
      .filter { release in
        guard !release.prerelease,
          !release.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          let tagVersion = Version(release.tag_name)
        else { return false }
        return tagVersion <= version.version
      }
      .compactMap { release -> (Release, Version)? in
        guard let tagVersion = Version(release.tag_name) else {
          return nil
        }
        return (release, tagVersion)
      }
      .sorted { $0.1 > $1.1 }
      .map { $0.0 }

    guard !matchingReleases.isEmpty else {
      throw ReleaseNotesError(version: appVersion)
    }

    status = .content(
      MarkdownContent {
        for release in matchingReleases {
          Heading(.level2) {
            if let url = URL(string: release.html_url) {
              InlineLink(release.name, destination: url)
            } else {
              release.name
            }
          }

          MarkdownContent {
            convertIssueReferencesToLinks(release.body)
          }
        }
      })
  }

  private func loadTestFlightReleaseNotes(for version: AppVersion) async throws {
    let releases = try await fetchAllReleases()

    let versionPrefix = "builds/\(version.version)/"
    let matchingReleases = releases.filter { release in
      release.prerelease && release.tag_name.hasPrefix(versionPrefix)
        && !release.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    let builds = matchingReleases.compactMap { release -> (Release, UInt)? in
      let components = release.tag_name.split(separator: "/")
      guard components.count == 3,
        let buildNumber = UInt(components[2])
      else {
        Logger.shared.warning("Invalid tag format: \(release.tag_name)")
        return nil
      }
      return (release, buildNumber)
    }

    let newerBuilds = builds.map(\.1).filter { $0 > version.build }
    if let latest = newerBuilds.max() {
      Logger.shared.debug(
        "Hiding \(newerBuilds.count) release(s) newer than current build \(version.build)")
      hiddenNewerBuilds = HiddenNewerBuilds(count: newerBuilds.count, latest: latest)
    }

    let sortedReleases =
      builds
      .filter { $0.1 <= version.build }
      .sorted { $0.1 > $1.1 }
      .map { $0.0 }

    guard !sortedReleases.isEmpty else {
      throw ReleaseNotesError(version: appVersion)
    }

    status = .content(
      MarkdownContent {
        for release in sortedReleases {
          Heading(.level2) {
            if let url = URL(string: release.html_url) {
              InlineLink(release.name, destination: url)
            } else {
              release.name
            }
          }

          Paragraph {
            Code(release.tag_name)
          }

          MarkdownContent {
            convertIssueReferencesToLinks(release.body)
          }
        }
      })
  }

  func loadReleaseNotes() async {
    guard let version = appVersion else {
      return
    }

    hiddenNewerBuilds = nil

    do {
      switch appConfiguration {
      case .AppStore:
        // App Store release notes
        try await loadAppStoreReleaseNotes(for: version)
      default:
        // TestFlight release notes
        try await loadTestFlightReleaseNotes(for: version)
      }
    } catch is CancellationError {
      // noop
    } catch {
      Logger.shared.error("Error loading release notes: \(error)")
      status = .error(error)
    }
  }
}

/// Explains why the list stops where it does when the running build is older
/// than the newest published one. Only ever shown on debug/TestFlight builds,
/// so the text stays hardcoded English.
private struct HiddenBuildsBanner: View {
  let hidden: ReleaseNotesViewModel.HiddenNewerBuilds
  let running: AppVersion
  let configuration: AppConfiguration

  private var detail: String {
    if configuration == .TestFlight {
      return
        "\(running.build) is a beta build. You can find the release notes of recent builds below."
    }

    let published =
      hidden.count == 1
      ? "Build \(hidden.latest) is published but not listed"
      : "\(hidden.count) newer builds, up to \(hidden.latest), are published but not listed"

    return """
      This install reports build \(running.build), and the list only shows builds up to the one \
      you are running. \(published).
      """
  }

  private var title: String {
    return switch configuration {
    case .Debug:
      "You are running a Debug build"
    case .Simulator:
      "You are running in the Simulator"
    case .TestFlight:
      "This is a TestFlight build"
    case .AppStore:
      preconditionFailure("This should not be shown on App Store builds")
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label {
        Text(verbatim: title)
          .bold()
      } icon: {
        Image(systemName: "info.bubble")
      }

      Text(verbatim: detail)
        .font(.footnote)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.green.opacity(0.15))
    )
  }
}

private struct ReleaseNotesBareView: View {
  @Environment(\.onTint) private var onTint
  @Binding var model: ReleaseNotesViewModel
  var showDismissButton = false
  var asksForTelemetry = false

  /// Read once, so the card stays up to show the choice that was just made.
  @State private var telemetryUnanswered = AppSettings.shared.telemetryOptIn == nil

  /// Beta builds only, and only until there is an answer: dismissing the notes
  /// without one leaves the question for the next build's notes.
  private var showsTelemetryAsk: Bool {
    asksForTelemetry && telemetryUnanswered && model.appConfiguration != .AppStore
      && AppFeatures.enabled(.telemetry)
  }

  private var title: String {
    var base = String(localized: .settings(.releaseNotesLabel))

    if model.appConfiguration == .TestFlight {
      base += " TestFlight"
    }

    return base
  }

  var body: some View {
    NavigationStack {
      ScrollView(.vertical) {
        VStack {
          if model.appConfiguration != .AppStore, let hidden = model.hiddenNewerBuilds,
            let running = model.appVersion
          {
            HiddenBuildsBanner(
              hidden: hidden, running: running, configuration: model.appConfiguration ?? .Simulator
            )
            .padding([.horizontal, .top])
            .transition(.opacity)
          }

          if showsTelemetryAsk {
            TelemetryBlock(card: .telemetryBeta)
              .padding([.horizontal, .top])
          }

          switch model.status {
          case .none:
            ProgressView()
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .padding(.top, 60)
              .transition(.opacity)
          case .content(let content):
            Markdown(content, baseURL: DocumentationLinks.releaseNotes)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding()
          case .error(let error):
            VStack {
              Text("😵")
                .font(.title)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
              if let errorDescription = (error as? any LocalizedError)?.errorDescription {
                Text("\(errorDescription)")
              } else {
                Text("\(error.localizedDescription)")
              }
            }
            .multilineTextAlignment(.center)
            .padding()
          }
        }
        .animation(.easeInOut, value: model.status)
        .animation(.easeInOut, value: model.hiddenNewerBuilds)
      }
      .refreshable {
        await model.loadReleaseNotes()
      }
      .navigationTitle(title)

      .apply {
        if #available(iOS 26.0, *) {
          $0.safeAreaBar(edge: .bottom) {
            if showDismissButton {
              Button {
                model.showReleaseNotes = false
              } label: {
                Text(.app(.ok))
                  .font(.headline)
                  .frame(maxWidth: .infinity)
                  .padding(.vertical, 6)
              }
              .buttonStyle(.glassProminent)
              .controlSize(.large)
              .padding()
            }
          }
        } else {
          $0.safeAreaInset(edge: .bottom) {
            if showDismissButton {
              Button {
                model.showReleaseNotes = false
              } label: {
                Text(.app(.ok))
                  .frame(maxWidth: .infinity)
                  .padding(.horizontal)
                  .padding(.vertical, 10)
              }
              .padding(.vertical, 10)

              .foregroundStyle(onTint)
              .bold()
              .background {
                Capsule()
                  .fill(Color.accentColor)
              }
              .padding()

              .background {
                Capsule()
                  .fill(.thickMaterial)
              }
              .padding(.horizontal, 20)
            }
          }
        }
      }
    }
    .tipJarLinks()
  }
}

struct ReleaseNotesCoverView: View {
  @Binding var releaseNotesModel: ReleaseNotesViewModel

  var body: some View {
    if let deck = releaseNotesModel.deck {
      WhatsNewDeckView(deck: deck) {
        releaseNotesModel.finishDeck()
      }
      .transition(.opacity)
    } else {
      ReleaseNotesBareView(
        model: $releaseNotesModel, showDismissButton: true, asksForTelemetry: true
      )
      .task {
        await releaseNotesModel.loadReleaseNotes()
      }
    }
  }
}

struct ReleaseNotesView: View {
  @State private var model = ReleaseNotesViewModel()

  var body: some View {
    ReleaseNotesBareView(model: $model)
      .task {
        await model.loadReleaseNotes()
      }
  }
}

private struct HelperView: View {
  @State var model = ReleaseNotesViewModel()
  var body: some View {
    ReleaseNotesCoverView(releaseNotesModel: $model)
  }

  init(version: AppVersion? = nil, appConfiguration: AppConfiguration? = nil) {
    _model = State(
      initialValue: ReleaseNotesViewModel(version: version, appConfiguration: appConfiguration))
  }
}

#Preview("Current") {
  HelperView()
}

#Preview("Debug") {
  HelperView(version: AppVersion(version: "1.9.0", build: "170"), appConfiguration: .Debug)
}

#Preview("Simulator") {
  HelperView(version: AppVersion(version: "1.9.0", build: "170"), appConfiguration: .Simulator)
}

#Preview("TestFlight") {
  HelperView(version: AppVersion(version: "1.9.0", build: "170"), appConfiguration: .TestFlight)
}

#Preview("AppStore") {
  HelperView(version: AppVersion(version: "1.9.0", build: "179"), appConfiguration: .AppStore)
}
