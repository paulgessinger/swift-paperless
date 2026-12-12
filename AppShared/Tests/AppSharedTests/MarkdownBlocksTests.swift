import Foundation
import Testing

@testable import AppShared

@Suite
struct MarkdownBlocksTests {
  private func text(_ block: MarkdownBlock) -> String {
    String(block.content.characters)
  }

  @Test("Headings, paragraphs and code blocks become separate blocks")
  func blockKinds() {
    let blocks = MarkdownBlock.parse(
      """
      ## Invoice
      Paid **in full**,
      not through the portal.

      ```
      line 1
      line 2
      ```

      ---
      """)

    #expect(blocks.map(\.kind) == [.heading(level: 2), .paragraph, .codeBlock, .thematicBreak])
    #expect(text(blocks[0]) == "Invoice")
    #expect(text(blocks[1]) == "Paid in full, not through the portal.")
    #expect(text(blocks[2]) == "line 1\nline 2")
  }

  @Test("Inline formatting and links stay on the block content")
  func inlineFormatting() throws {
    let blocks = MarkdownBlock.parse("**bold** `code` [link](https://example.com)")
    let content = try #require(blocks.first).content

    #expect(blocks.count == 1)
    #expect(content.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
    #expect(content.runs.contains { $0.inlinePresentationIntent == .code })
    #expect(content.runs.contains { $0.link == URL(string: "https://example.com") })
    #expect(content.runs.allSatisfy { $0.presentationIntent == nil })
  }

  @Test("List items carry their marker and nesting depth")
  func lists() {
    let blocks = MarkdownBlock.parse(
      """
      - one
      - two
        - nested

      3. three
      4. four

      > quoted
      """)

    #expect(blocks.map(text) == ["one", "two", "nested", "three", "four", "quoted"])
    #expect(
      blocks.map(\.listMarker) == [.bullet, .bullet, .bullet, .number(3), .number(4), nil])
    #expect(blocks.map(\.listDepth) == [1, 1, 2, 1, 1, 0])
    #expect(blocks.map(\.isQuoted) == [false, false, false, false, false, true])
  }

  @Test("Only the first paragraph of a list item gets a marker")
  func multiParagraphListItem() {
    let blocks = MarkdownBlock.parse(
      """
      - first

        continued
      """)

    #expect(blocks.map(text) == ["first", "continued"])
    #expect(blocks.map(\.listMarker) == [.bullet, nil])
    #expect(blocks.map(\.listDepth) == [1, 1])
  }

  @Test("Plain text is one paragraph")
  func plainText() {
    let blocks = MarkdownBlock.parse("Checked against the bank statement.")
    #expect(blocks.map(\.kind) == [.paragraph])
    #expect(blocks.map(text) == ["Checked against the bank statement."])
  }
}
