//
//  DetailComponents.swift
//  AppViews
//
//  Created by Paul Gessinger on 21.02.26.
//

import AppShared
import Common
import DataModel
import SwiftUI

extension Common.SchemeToken where Value == Color {
  fileprivate static var editButtonColor: Self {
    .init(light: Color(white: 0.3), dark: Color(white: 0.5))
  }

  fileprivate static var backgroundColor: Self {
    .init(light: Color(white: 0.97), dark: Color(white: 0.2))
  }
}

/// Large list and detail views that never show as popovers. Metadata, notes and
/// content cover the full screen on compact width; the rest are sheets.
public enum AuxiliarySheet: Identifiable, Hashable {
  case metadata
  case notes
  case content
  case duplicates
  case shareLink
  case detailFields

  public var id: Self { self }
}

/// What a zoom transition starts from, named after what it opens.
public enum TransitionID: Hashable {
  /// The full screen preview.
  case doc
  case editor(DetailField)
  case sheet(AuxiliarySheet)
}

public enum AspectLabel {
  case text(String)
  /// Each on its own line.
  case lines([String])
  case notAssigned
  case `private`
  case invalid

  public var displayText: String? {
    switch self {
    case .text(let value): value
    case .lines(let lines): lines.joined(separator: "\n")
    case .private: String(localized: .permissions(.private))
    case .invalid: String(localized: .customFields(.invalidValue))
    case .notAssigned: nil
    }
  }

  public var isPrivate: Bool {
    if case .private = self { return true }
    return false
  }
}

public struct EditableAspect: View {
  /// What tapping does, shown by the symbol at the trailing edge.
  public enum Accessory {
    case edit
    case locked
    /// Opens something other than an editor.
    case disclosure
    /// The value is only shown.
    case none

    public var systemImage: String? {
      switch self {
      case .edit: "pencil"
      case .locked: "lock.fill"
      case .disclosure: "chevron.right"
      case .none: nil
      }
    }

    public var isTappable: Bool {
      switch self {
      case .edit, .disclosure: true
      case .locked, .none: false
      }
    }
  }

  /// Something the value refers to, which can be opened without editing it.
  public struct OpenItem: Identifiable {
    public let id: String
    public let title: String
    public let open: () -> Void

    public init(id: String, title: String, open: @escaping () -> Void) {
      self.id = id
      self.title = title
      self.open = open
    }
  }

  let title: String?
  let label: AspectLabel
  let systemImage: String
  let transitionID: TransitionID?
  let namespace: Namespace.ID?
  let action: (() -> Void)?
  let accessory: Accessory
  /// Has a full row, so the label may take several lines.
  let wide: Bool
  /// Opened by a button of their own, which works on a locked field too.
  let openItems: [OpenItem]

  @ScaledMetric(relativeTo: .body)
  private var fontSizeRaw = 15

  @ScaledMetric(relativeTo: .body)
  private var iconDiameter: CGFloat = 32

  private var fontSize: CGFloat {
    min(fontSizeRaw, 20)
  }

  private var pillPadding: CGFloat {
    2 + fontSize / 6
  }

  private var iconImagePadding: CGFloat {
    iconDiameter * 0.22
  }

  @SchemeValue(.backgroundColor)
  private var backgroundColor

  @SchemeValue(light: Color(white: 0.9), dark: Color(white: 0.35))
  private var iconBackgroundColor: Color

  @SchemeValue(.editButtonColor)
  private var editButtonColor

  public init(
    title: String? = nil,
    label: AspectLabel,
    systemImage: String,
    action: (() -> Void)? = nil,
    transitionID: TransitionID? = nil,
    namespace: Namespace.ID? = nil,
    accessory: Accessory = .edit,
    wide: Bool = false,
    openItems: [OpenItem] = []
  ) {
    self.title = title
    self.label = label
    self.systemImage = systemImage
    self.action = action
    self.transitionID = transitionID
    self.namespace = namespace
    self.accessory = accessory
    self.wide = wide
    self.openItems = openItems
  }

  /// Half the height of a pill with one line, which makes that a capsule.
  private var cornerRadius: CGFloat {
    iconDiameter / 2 + pillPadding
  }

  private var accessibilityText: Text {
    if let title {
      Text(verbatim: "\(title): \(label.displayText ?? "")")
    } else {
      Text(label.displayText ?? "")
    }
  }

  @ViewBuilder
  private var labelText: some View {
    switch label {
    case .lines(let lines):
      VStack(alignment: .leading, spacing: 1) {
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
          Text(line).lineLimit(1)
        }
      }
    case .invalid:
      Label(label.displayText ?? "", systemImage: "exclamationmark.triangle.fill")
        .labelStyle(.titleAndIcon)
        .foregroundStyle(.red)
        .lineLimit(1)
    default:
      Text(label.displayText ?? "—")
        .lineLimit(wide ? 3 : 1)
        .multilineTextAlignment(.leading)
    }
  }

  public var body: some View {
    Button {
      action?()
    } label: {
      HStack(spacing: 0) {
        ZStack {
          Circle().fill(iconBackgroundColor)
          Image(systemName: systemImage)
            .resizable()
            .scaledToFit()
            .padding(iconImagePadding)
        }
        .frame(width: iconDiameter, height: iconDiameter)
        .padding(.vertical, pillPadding)
        .padding(.leading, pillPadding)

        VStack(alignment: .leading, spacing: 1) {
          if let title {
            Text(verbatim: title)
              .font(.caption2)
              .fontWeight(.semibold)
              .textCase(.uppercase)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
          labelText
            .italic(label.isPrivate)
            .truncationMode(.tail)
        }
        .padding(.leading, 8)
        .padding(.vertical, wide ? 4 : 2)

        Spacer(minLength: 8)

        if !openItems.isEmpty {
          Color.clear.frame(width: openButtonWidth, height: 1)
        }

        accessoryImage
      }
      .font(.system(size: fontSize))
      .frame(maxWidth: .infinity)
      .background {
        RoundedRectangle(cornerRadius: cornerRadius)
          .fill(backgroundColor)
      }
      .dynamicTypeSize(...DynamicTypeSize.large)
      .apply {
        if let transitionID, let namespace {
          $0.backport.matchedTransitionSource(id: transitionID, in: namespace)
        } else {
          $0
        }
      }
    }
    .accessibilityLabel(accessibilityText)
    .buttonStyle(.plain)
    .allowsHitTesting(accessory.isTappable)
    .overlay(alignment: .trailing) {
      if !openItems.isEmpty {
        HStack(spacing: 0) {
          openButton
          // Puts the button where the label leaves room for it.
          accessoryImage.hidden()
        }
        .font(.system(size: fontSize))
        .dynamicTypeSize(...DynamicTypeSize.large)
      }
    }
  }

  private var openButtonWidth: CGFloat { 40 }

  @ViewBuilder
  private var accessoryImage: some View {
    if let image = accessory.systemImage {
      Image(systemName: image)
        .foregroundStyle(editButtonColor)
        .padding(.trailing, 2 + fontSize / 2)
    }
  }

  @ViewBuilder
  private var openButton: some View {
    let image = Image(systemName: "arrow.up.right.circle.fill")
      .imageScale(.large)
      .foregroundStyle(.tint)
      .frame(width: openButtonWidth)
      .frame(maxHeight: .infinity)
      .contentShape(.rect)
    Group {
      if openItems.count == 1, let item = openItems.first {
        Button(action: item.open) { image }
      } else {
        Menu {
          ForEach(openItems) { item in
            Button(item.title, action: item.open)
          }
        } label: {
          image
        }
      }
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title.map { Text(.app(.documentDetailOpenField($0))) } ?? Text(.app(.open)))
  }
}

public struct DocumentTagsSection: View {
  @SchemeValue(.editButtonColor)
  private var editButtonColor

  @SchemeValue(.backgroundColor)
  private var backgroundColor

  @SchemeValue(light: Color(white: 0.9), dark: Color(white: 0.3))
  private var editButtonBackground

  @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 14

  let tags: [Tag?]
  let action: (() -> Void)?
  let transitionID: TransitionID?
  let namespace: Namespace.ID?
  let enabled: Bool
  let emptyText: LocalizedStringResource

  /// - Parameter emptyText: shown when there are no tags.
  public init(
    tags: [Tag?], action: (() -> Void)?, transitionID: TransitionID?, namespace: Namespace.ID?,
    enabled: Bool = true, emptyText: LocalizedStringResource = .app(.createDocumentNoTags)
  ) {
    self.tags = tags
    self.action = action
    self.transitionID = transitionID
    self.namespace = namespace
    self.enabled = enabled
    self.emptyText = emptyText
  }

  public var body: some View {
    HStack(alignment: .top) {
      Button {
        action?()
      } label: {
        TagsView(
          tags: tags, action: nil,
          content: {
            if tags.isEmpty {
              Text(emptyText)
                .foregroundStyle(.secondary)
            }
            Image(systemName: enabled ? "pencil" : "lock.fill")
              .resizable()
              .scaledToFit()
              .frame(width: iconSize, height: iconSize)
              .foregroundStyle(editButtonColor)
              .padding(iconSize / 3 + 2)
              .background(Circle().fill(backgroundColor))
          }
        )
      }
      .buttonStyle(.plain)
      .allowsHitTesting(enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .dynamicTypeSize(...DynamicTypeSize.large)
    .apply {
      if let transitionID, let namespace {
        $0.backport.matchedTransitionSource(id: transitionID, in: namespace)
      } else {
        $0
      }
    }
  }
}

public struct DocumentTitleView: View {
  let title: String
  let transitionID: TransitionID?
  let namespace: Namespace.ID?
  let action: () -> Void
  let enabled: Bool

  public init(
    title: String, transitionID: TransitionID?, namespace: Namespace.ID?,
    action: @escaping () -> Void, enabled: Bool = true
  ) {
    self.title = title
    self.transitionID = transitionID
    self.namespace = namespace
    self.action = action
    self.enabled = enabled
  }

  private let lineLimit = 3

  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @State private var isExpanded = false
  @State private var isTruncated = false

  // Truncation + the "More" button only make sense on compact (iPhone). On
  // iPad the inspector is wide enough — and resizable — that any line cap
  // is misleading; just let the title flow as long as it needs.
  private var truncates: Bool { horizontalSizeClass != .regular }

  @SchemeValue(.editButtonColor)
  private var editButtonColor

  @SchemeValue(.backgroundColor)
  private var backgroundColor

  private var titleText: Text {
    Text(title)
      .font(.title2)
      .fontWeight(.semibold)
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 8) {
        Button(action: action) {
          titleText
            .lineLimit(truncates && !isExpanded ? lineLimit : nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
              // Skip the truncation measurement entirely on iPad — the
              // measurement only fires on appear / title change, so it
              // can't keep up with inspector resizing and would otherwise
              // leave the "More" button stuck visible.
              Group {
                if truncates {
                  GeometryReader { displayedProxy in
                    titleText
                      .fixedSize(horizontal: false, vertical: true)
                      .frame(width: displayedProxy.size.width, alignment: .leading)
                      .hidden()
                      .background(
                        GeometryReader { fullProxy in
                          // On the sizes rather than on appear: in the Share
                          // Extension the first layout is not the final one.
                          Color.clear.onChange(
                            of: fullProxy.size.height > displayedProxy.size.height + 1,
                            initial: true
                          ) { _, truncated in
                            isTruncated = truncated
                          }
                        }
                      )
                  }
                }
              }
            )
        }
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
        .allowsHitTesting(enabled)
        .apply {
          if let transitionID, let namespace {
            $0.backport.matchedTransitionSource(id: transitionID, in: namespace)
          } else {
            $0
          }
        }

        if enabled {
          Button(action: action) {
            Image(systemName: "pencil")
              .foregroundStyle(editButtonColor)
              .font(.callout)
              .padding(6)
              .background(Circle().fill(backgroundColor))
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("documentEditButton")
          .padding(.top, 3)
        } else {
          Image(systemName: "lock.fill")
            .foregroundStyle(editButtonColor)
            .font(.callout)
            .padding(6)
            .background(Circle().fill(backgroundColor))
            .padding(.top, 3)
        }
      }

      if truncates && (isTruncated || isExpanded) {
        Button {
          withAnimation(.spring(duration: 0.15)) {
            isExpanded.toggle()
          }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "chevron.down")
              .rotationEffect(isExpanded ? .degrees(180) : .zero)
            Text(.app(.more))
          }
          .font(.footnote)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 6)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Pull the row up visually *and* shift its hit area — `.offset` only
        // moves the rendering, so the original button frame stayed at the
        // un-offset position and the visible chevron tapped on nothing.
        .padding(.top, -5)
      }
    }
  }
}

// MARK: - Suggestions

public struct SuggestionPill: View {
  let text: String
  let action: () -> Void

  public init(text: String, action: @escaping () -> Void) {
    self.text = text
    self.action = action
  }

  public var body: some View {
    Button(action: action) {
      Text(text)
        .font(.footnote)
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: 200, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        .foregroundStyle(Color.accentColor)
    }
    .buttonStyle(.plain)
  }
}

public struct SuggestionsRow<Content: View>: View {
  let content: () -> Content

  public init(@ViewBuilder content: @escaping () -> Content) {
    self.content = content
  }

  public var body: some View {
    Divider()
    CustomSectionRow {
      HFlow {
        content()
      }
    }
  }
}
