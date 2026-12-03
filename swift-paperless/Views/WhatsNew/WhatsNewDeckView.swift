import AppShared
import AppViews
import Common
import MarkdownUI
import SwiftUI

extension EnvironmentValues {
  /// What relative images and links in a deck resolve against.
  @Entry var whatsNewBaseURL: URL = DocumentationLinks.releaseNotes
}

struct WhatsNewDeckView: View {
  let deck: WhatsNewDeck
  var finishLabel = String(localized: .app(.done))
  let onDismiss: () -> Void

  @State private var page = 0
  @State private var footerHeight: CGFloat = 0

  private var isLastPage: Bool {
    page >= deck.pages.count - 1
  }

  var body: some View {
    NavigationStack {
      // Not a paging `TabView`: inside this layout it drops animated selection
      // changes, and jumps instead of sliding when the parent re-renders.
      ScrollView(.horizontal) {
        // Not lazy: after Next, a lazy stack makes a swipe back jump to where
        // it started.
        HStack(spacing: 0) {
          ForEach(deck.pages.indices, id: \.self) { index in
            PageView(page: deck.pages[index])
              // Pages scroll under the footer, but end above it.
              .contentMargins(.bottom, footerHeight, for: .scrollContent)
              .containerRelativeFrame(.horizontal)
              .id(index)
          }
        }
        .scrollTargetLayout()
      }
      .scrollTargetBehavior(.paging)
      .scrollIndicators(.hidden)
      .scrollPosition(id: Binding(get: { page }, set: { if let new = $0 { page = new } }))
      .safeAreaInset(edge: .top) {
        if deck.pages.count > 1 {
          skipButton
        }
      }
      .overlay(alignment: .bottom) {
        footer
          .onGeometryChange(for: CGFloat.self) {
            $0.size.height
          } action: {
            footerHeight = $0
          }
      }
      .toolbar(.hidden, for: .navigationBar)
    }
    .tipJarLinks()
  }

  /// Fades rather than leaving the layout: changing the navigation bar while
  /// `page` flips mid-swipe cancels the swipe.
  private var skipButton: some View {
    Button {
      onDismiss()
    } label: {
      // The bare word is too small a target once it's out of the toolbar.
      Text(.app(.skip))
        .padding(.vertical, 10)
        .padding(.trailing, 24)
        .contentShape(Rectangle())
    }
    .opacity(isLastPage ? 0 : 1)
    .disabled(isLastPage)
    .animation(.default, value: isLastPage)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal)
  }

  private var footer: some View {
    VStack(spacing: 12) {
      if deck.pages.count > 1 {
        HStack(spacing: 8) {
          ForEach(deck.pages.indices, id: \.self) { index in
            Circle()
              .fill(index == page ? Color.accentColor : Color.secondary.opacity(0.3))
              .frame(width: 7, height: 7)
          }
        }
        .accessibilityHidden(true)
      }

      Button {
        if isLastPage {
          onDismiss()
        } else {
          withAnimation { page += 1 }
        }
      } label: {
        Text(verbatim: isLastPage ? finishLabel : String(localized: .app(.next)))
          .font(.headline)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 6)
      }
      .backport.glassProminentButtonStyle(or: .borderedProminent)
      .controlSize(.large)
    }
    .frame(maxWidth: 540)
    .padding()
  }
}

private struct PageView: View {
  let page: WhatsNewDeck.Page

  var body: some View {
    ScrollView {
      VStack(spacing: 16) {
        VStack(spacing: 6) {
          Text(verbatim: page.title)
            .font(.largeTitle)
            .bold()
          if let subtitle = page.subtitle {
            Text(verbatim: subtitle)
              .font(.title3)
              .foregroundStyle(.secondary)
          }
        }
        .multilineTextAlignment(.center)

        VStack(alignment: .leading, spacing: 14) {
          ForEach(page.blocks.indices, id: \.self) { index in
            switch page.blocks[index] {
            case .card(let card):
              CardView(card: card, moreLabel: String(localized: .app(.learnMore)))
            case .tip(let card):
              TipBlock(card: card)
            case .telemetry(let card):
              if AppFeatures.enabled(.telemetry) {
                TelemetryBlock(card: card)
              }
            }
          }
        }
      }
      .frame(maxWidth: 540)
      .padding([.horizontal, .bottom])
      .frame(maxWidth: .infinity)
    }
    // Without this, the page could cut its content off at the bottom safe area
    // instead of letting it scroll under the footer to the screen edge.
    .scrollClipDisabled()
  }
}

extension WhatsNewDeck.Card {
  fileprivate var tintColor: Color {
    switch tint {
    case "blue": .blue
    case "indigo": .indigo
    case "orange": .orange
    case "pink": .pink
    case "purple": .purple
    case "red": .red
    case "teal": .teal
    default: .accentColor
    }
  }

  /// Inline Markdown, so a card's line can carry a link. Trimmed because a
  /// YAML block scalar ends in a newline. Links are made absolute, because
  /// the system can't open a URL that only carries its base.
  fileprivate func attributedText(relativeTo baseURL: URL) -> AttributedString {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      var result = try? AttributedString(
        markdown: text,
        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace),
        baseURL: baseURL)
    else {
      return AttributedString(text)
    }
    for (link, range) in result.runs[\.link] {
      if let link {
        result[range].link = link.absoluteURL
      }
    }
    return result
  }
}

private struct IconTile: View {
  let card: WhatsNewDeck.Card
  var size: CGFloat = 44

  /// The symbol comes from published content and may be newer than this OS.
  private var symbol: String {
    UIImage(systemName: card.icon) == nil ? "sparkles" : card.icon
  }

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: size * 0.5))
      .foregroundStyle(card.tintColor)
      .frame(width: size, height: size)
      .background(card.tintColor.opacity(0.15), in: RoundedRectangle(cornerRadius: size / 4))
      .accessibilityHidden(true)
  }
}

private struct CardView: View {
  let card: WhatsNewDeck.Card
  let moreLabel: String

  @Environment(\.whatsNewBaseURL) private var baseURL
  /// The handler outside this card, which gets every other link.
  @Environment(\.openURL) private var openOtherURL
  @State private var showsDetail = false

  /// Marks the inline "more" link, which opens the detail page.
  private static let detailURL = URL(string: "swift-paperless-card-detail:")!

  var body: some View {
    VStack(spacing: 14) {
      if let url = card.imageURL(relativeTo: baseURL) {
        CardImage(url: url, shadow: card.imageShadow)
      }
      row
    }
    .navigationDestination(isPresented: $showsDetail) {
      DetailView(card: card)
    }
  }

  /// The card's line with the "more" link at its end, so the link shares the
  /// last line instead of taking one of its own.
  private var text: AttributedString {
    var text = card.attributedText(relativeTo: baseURL)
    if card.detail != nil {
      var more = AttributedString(moreLabel)
      more.link = Self.detailURL
      text += AttributedString(" ") + more
    }
    return text
  }

  private var row: some View {
    HStack(alignment: .top, spacing: 14) {
      IconTile(card: card)

      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: card.title)
          .font(.headline)
        Text(text)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .environment(
            \.openURL,
            OpenURLAction { url in
              if url == Self.detailURL {
                showsDetail = true
              } else {
                openOtherURL(url)
              }
              return .handled
            })
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

/// Holds its height while loading so the page doesn't jump, and collapses if the
/// image can't be loaded: the card still reads fine without it.
private struct CardImage: View {
  let url: URL
  var height: CGFloat = 140
  var shadow = false

  @State private var failed = false
  @Environment(\.colorScheme) private var colorScheme

  /// A drop shadow vanishes on a dark page, so dark mode gets a faint glow
  /// that follows the image's outline instead.
  private var shadowColor: Color {
    guard shadow else { return .clear }
    return colorScheme == .dark ? .white.opacity(0.18) : .black.opacity(0.22)
  }

  var body: some View {
    if !failed {
      AsyncImage(url: url) { phase in
        switch phase {
        case .success(let image):
          image
            .resizable()
            .scaledToFit()
            .shadow(
              color: shadowColor, radius: colorScheme == .dark ? 14 : 10,
              y: colorScheme == .dark ? 0 : 6)
        case .failure:
          Color.clear.onAppear { failed = true }
        default:
          ProgressView()
        }
      }
      .frame(maxWidth: .infinity)
      .frame(height: height)
      .accessibilityHidden(true)
    }
  }
}

private struct TipBlock: View {
  let card: WhatsNewDeck.Card

  var body: some View {
    VStack(spacing: 14) {
      CardView(card: card, moreLabel: String(localized: .app(.learnMore)))
      TipJarQuickOptions()
    }
    .padding()
    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 16))
  }
}

/// Records the choice in ``AppSettings/telemetryOptIn``. Sharing and not
/// sharing are two equal buttons, and neither is chosen until the user taps one.
/// Needs a `NavigationStack` around it for the card's detail page.
struct TelemetryBlock: View {
  var card: WhatsNewDeck.Card = .telemetry

  @Bindable private var appSettings = AppSettings.shared

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      CardView(card: card, moreLabel: String(localized: .telemetry(.onboardingMore)))

      HStack(spacing: 10) {
        choiceButton(String(localized: .telemetry(.onboardingDontShare)), value: false)
        choiceButton(String(localized: .telemetry(.onboardingShare)), value: true)
      }

      Text(.telemetry(.onboardingChangeLater))
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
    .padding()
    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 16))
  }

  @ViewBuilder
  private func choiceButton(_ title: String, value: Bool) -> some View {
    let isSelected = appSettings.telemetryOptIn == value
    let button = Button {
      appSettings.telemetryOptIn = value
    } label: {
      Label {
        Text(verbatim: title)
      } icon: {
        if isSelected { Image(systemName: "checkmark") }
      }
      .frame(maxWidth: .infinity)
    }
    .controlSize(.large)
    .accessibilityAddTraits(isSelected ? .isSelected : [])

    if isSelected {
      button.buttonStyle(.borderedProminent)
    } else {
      button.buttonStyle(.bordered)
    }
  }
}

private struct DetailView: View {
  let card: WhatsNewDeck.Card

  @Environment(\.whatsNewBaseURL) private var baseURL
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    ScrollView {
      VStack(spacing: 24) {
        header
        Divider()
        Markdown(
          (card.detail ?? "").keepingImages(dark: colorScheme == .dark), baseURL: baseURL
        )
        .markdownTheme(.whatsNew(tint: card.tintColor))
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxWidth: 540)
      .padding()
      .frame(maxWidth: .infinity)
    }
    .navigationBarTitleDisplayMode(.inline)
  }

  /// Repeats the card, so the screen reads as the card opened up.
  private var header: some View {
    VStack(spacing: 12) {
      if let url = card.imageURL(relativeTo: baseURL) {
        CardImage(url: url, height: 120, shadow: card.imageShadow)
      } else {
        IconTile(card: card, size: 72)
      }
      Text(verbatim: card.title)
        .font(.title)
        .bold()
      Text(card.attributedText(relativeTo: baseURL))
        .font(.title3)
        .foregroundStyle(.secondary)
    }
    .multilineTextAlignment(.center)
    .padding(.top, 8)
  }
}

extension Theme {
  /// Roomier than `.basic`, with headings and links in the card's tint and
  /// block quotes drawn as callouts.
  @MainActor
  fileprivate static func whatsNew(tint: Color) -> Theme {
    Theme.basic
      .link {
        ForegroundColor(tint)
      }
      .heading3 { configuration in
        configuration.label
          .markdownMargin(top: .rem(1.5), bottom: .rem(0.5))
          .markdownTextStyle {
            FontWeight(.semibold)
            FontSize(.em(1.15))
            ForegroundColor(tint)
          }
      }
      .paragraph { configuration in
        configuration.label
          .fixedSize(horizontal: false, vertical: true)
          .relativeLineSpacing(.em(0.25))
          .markdownMargin(top: .zero, bottom: .em(1))
      }
      .listItem { configuration in
        configuration.label
          .markdownMargin(top: .em(0.4))
      }
      .blockquote { configuration in
        configuration.label
          .relativeLineSpacing(.em(0.2))
          .padding(14)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
          .markdownMargin(top: .zero, bottom: .em(1))
      }
      .image { configuration in
        configuration.label
          .clipShape(RoundedRectangle(cornerRadius: 12))
          .markdownMargin(top: .em(0.5), bottom: .em(1))
      }
  }
}

extension WhatsNewDeck {
  // swift-format-ignore
  static let sample = try! WhatsNewDeck(json: Data(#"""
    {
      "version": "1.10.0",
      "pages": [
        {
          "title": "What's new in 1.10",
          "subtitle": "Document details",
          "blocks": [
            {
              "type": "card",
              "icon": "doc.text.image",
              "title": "Redesigned detail screen",
              "text": "Clearer metadata and sheet-based editing.",
              "detail": "The document detail screen has been completely redesigned with clearer metadata and sheet-based editing for tags, correspondent, document type, storage path, dates, ASN, custom fields, and owner.\n\n- Horizontal PDF paging with a page indicator\n- In-document search in the full-screen preview\n- Delete documents from the detail screen\n\nEnjoying the app? [Leave a tip](https://swift-paperless.app/tip)."
            },
            {
              "type": "card",
              "icon": "magnifyingglass",
              "tint": "blue",
              "title": "In-document search",
              "text": "Search right in the full-screen preview."
            },
            {
              "type": "card",
              "icon": "note.text",
              "tint": "orange",
              "title": "Note counts",
              "text": "See how many notes a document has."
            }
          ]
        },
        {
          "title": "Everything else",
          "blocks": [
            {
              "type": "card",
              "icon": "rectangle.split.3x1",
              "tint": "indigo",
              "title": "Multi-column iPad layout",
              "text": "Much better use of the larger screen."
            },
            {
              "type": "card",
              "icon": "tag",
              "tint": "teal",
              "title": "Nested tags",
              "text": "Support for hierarchical tags."
            },
            {
              "type": "card",
              "icon": "plus.circle",
              "title": "Quick add",
              "text": "Create tags and types while searching."
            }
          ]
        },
        {
          "title": "Help Swift Paperless",
          "subtitle": "Two optional ways to help.",
          "blocks": [
            {
              "type": "tip",
              "icon": "heart.fill",
              "tint": "red",
              "title": "Leave a tip",
              "text": "Placeholder text about supporting development."
            },
            {
              "type": "telemetry",
              "icon": "chart.bar",
              "title": "Share anonymous usage",
              "text": "Placeholder text about what is shared.",
              "detail": "Placeholder: the description of what is sent gets written with the telemetry implementation."
            }
          ]
        }
      ]
    }
    """#.utf8))
}

#Preview {
  WhatsNewDeckView(deck: .sample) {}
}

#if DEBUG
  private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // WhatsNew
    .deletingLastPathComponent()  // Views
    .deletingLastPathComponent()  // swift-paperless
    .deletingLastPathComponent()

  /// `just whats-new-serve` serves `docs/` here, laid out like the site.
  private let docsServer = URL(string: "http://localhost:5006/")!

  /// The newest deck `just whats-new-watch` wrote into the repo's `docs/whats_new`.
  private func generatedDeckFile() -> URL? {
    let directory = repoRoot.appending(path: "docs/whats_new")
    let files =
      (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
      ?? []
    return
      files
      .compactMap { file in
        Version(file.deletingPathExtension().lastPathComponent).map { ($0, file) }
      }
      .max { $0.0 < $1.0 }?.1
  }

  /// Reloads whenever the deck file changes, so `just whats-new-serve` makes
  /// edits to the release note show up live. Images come from that server,
  /// which resolves them the way the site does.
  private struct GeneratedDeckPreview: View {
    @State private var deck: WhatsNewDeck?
    @State private var error: String?
    @State private var loaded: (url: URL, modified: Date)?

    var body: some View {
      Group {
        if let deck {
          WhatsNewDeckView(deck: deck) {}
            .environment(\.whatsNewBaseURL, docsServer.appending(path: "release_notes/"))
        } else {
          Text(
            verbatim: error
              ?? "Run `just whats-new-serve`."
          )
          .padding()
        }
      }
      .task {
        while !Task.isCancelled {
          reloadIfChanged()
          try? await Task.sleep(for: .seconds(1))
        }
      }
    }

    private func reloadIfChanged() {
      guard let url = generatedDeckFile(),
        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
          .contentModificationDate,
        loaded?.url != url || loaded?.modified != modified
      else { return }
      loaded = (url, modified)
      do {
        deck = try WhatsNewDeck(json: Data(contentsOf: url))
        error = nil
      } catch {
        self.error = "Could not load \(url.lastPathComponent): \(error)"
      }
    }
  }

  #Preview("Generated") {
    GeneratedDeckPreview()
  }
#endif
