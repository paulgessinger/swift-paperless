//
//  MarkdownBlocks.swift
//  AppShared
//

import Foundation

/// A block of a Markdown document, such as a paragraph or a list item, whose
/// `content` keeps its inline formatting (emphasis, code, links) for `Text`.
///
/// `AttributedString(markdown:)` parses block syntax, but `Text` renders the
/// result as one run with no line breaks between blocks. Views lay out these
/// blocks one by one instead.
public struct MarkdownBlock: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    case paragraph
    case heading(level: Int)
    case codeBlock
    case thematicBreak
  }

  /// A list marker, set on the first paragraph of a list item only.
  public enum ListMarker: Equatable, Sendable {
    case bullet
    case number(Int)
  }

  public var kind: Kind
  public var content: AttributedString
  /// Number of lists this block is nested in.
  public var listDepth: Int
  public var listMarker: ListMarker?
  public var isQuoted: Bool

  public init(
    kind: Kind, content: AttributedString, listDepth: Int = 0,
    listMarker: ListMarker? = nil, isQuoted: Bool = false
  ) {
    self.kind = kind
    self.content = content
    self.listDepth = listDepth
    self.listMarker = listMarker
    self.isQuoted = isQuoted
  }

  /// Splits `markdown` into blocks. Text that fails to parse comes back as a
  /// single plain paragraph.
  public static func parse(_ markdown: String) -> [MarkdownBlock] {
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
    guard let attributed = try? AttributedString(markdown: markdown, options: options) else {
      return [MarkdownBlock(kind: .paragraph, content: AttributedString(markdown))]
    }

    var blocks: [MarkdownBlock] = []
    var markedListItems: Set<Int> = []

    for (intent, range) in attributed.runs[\.presentationIntent] {
      var content = AttributedString(attributed[range])
      content.presentationIntent = nil

      guard let intent, let innermost = intent.components.first else {
        blocks.append(MarkdownBlock(kind: .paragraph, content: content))
        continue
      }

      let kind: Kind =
        switch innermost.kind {
        case .header(let level): .heading(level: level)
        case .codeBlock: .codeBlock
        case .thematicBreak: .thematicBreak
        default: .paragraph
        }

      if kind == .codeBlock, content.characters.last == "\n" {
        content.characters.removeLast()
      }

      var block = MarkdownBlock(kind: kind, content: content)
      for component in intent.components {
        switch component.kind {
        case .orderedList, .unorderedList:
          block.listDepth += 1
        case .blockQuote:
          block.isQuoted = true
        default:
          break
        }
      }

      // The innermost list item decides the marker; later paragraphs of the
      // same item are indented without one.
      if let itemIndex = intent.components.firstIndex(where: {
        if case .listItem = $0.kind { true } else { false }
      }) {
        let item = intent.components[itemIndex]
        let isOrdered =
          itemIndex + 1 < intent.components.count
          && intent.components[itemIndex + 1].kind == .orderedList
        if case .listItem(let ordinal) = item.kind,
          markedListItems.insert(item.identity).inserted
        {
          block.listMarker = isOrdered ? .number(ordinal) : .bullet
        }
      }

      blocks.append(block)
    }

    return blocks
  }
}
