//
//  NamedFileLinkTests.swift
//  AppShared
//

import Foundation
import Testing

@testable import AppShared

@Suite
struct NamedFileLinkTests {
  private func makeCanonical(_ contents: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("NamedFileLinkTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("archive.pdf")
    try Data(contents.utf8).write(to: url)
    return url
  }

  @Test func stagesUnderTheGivenName() throws {
    let canonical = try makeCanonical("hello")
    let staged = try #require(NamedFileLink.stage(canonical, as: "notes.txt"))
    #expect(staged.lastPathComponent == "notes.txt")
    #expect(try String(contentsOf: staged, encoding: .utf8) == "hello")
  }

  @Test func keepsItsBytesWhenTheCanonicalFileIsReplaced() throws {
    let canonical = try makeCanonical("old")
    let staged = try #require(NamedFileLink.stage(canonical, as: "scan.png"))
    let replacement = canonical.deletingLastPathComponent().appendingPathComponent("new.tmp")
    try Data("new".utf8).write(to: replacement)
    _ = try FileManager.default.replaceItemAt(canonical, withItemAt: replacement)
    #expect(try String(contentsOf: staged, encoding: .utf8) == "old")
  }

  private static let whatsApp = "net.whatsapp.WhatsApp.ShareExtension"

  @Test(
    .bug("https://github.com/paulgessinger/swift-paperless/issues/889", id: 889),
    arguments: [
      ("2026-01-01 Test — Short — Name.pdf", "2026-01-01 Test - Short - Name.pdf"),
      ("2026-01-01 Rechnung für Straße.pdf", "2026-01-01 Rechnung fur Strasse.pdf"),
      ("2026-01-01 Счёт 🎉.pdf", "2026-01-01 Scet .pdf"),
    ])
  func whatsAppGetsAnASCIIName(name: String, expected: String) throws {
    let canonical = try makeCanonical("hello")
    let staged = try #require(NamedFileLink.stage(canonical, as: name))
    try FileManager.default.removeItem(at: canonical)
    let link = NamedFileLink.link(staged, for: Self.whatsApp)
    #expect(link.lastPathComponent == expected)
    #expect(try String(contentsOf: link, encoding: .utf8) == "hello")
  }

  @Test(arguments: [nil, "com.apple.UIKit.activity.AirDrop", "com.apple.UIKit.activity.Mail"])
  func otherTargetsGetTheStagedFile(activityType: String?) throws {
    let staged = try #require(NamedFileLink.stage(try makeCanonical("hello"), as: "A — B.pdf"))
    #expect(NamedFileLink.link(staged, for: activityType) == staged)
  }

  @Test func keepsTheStagedFileWhenTheASCIINameIsTooLong() throws {
    let name = "2026-01-01 A." + String(repeating: "請", count: 80)
    let staged = try #require(NamedFileLink.stage(try makeCanonical("hello"), as: name))
    #expect(NamedFileLink.link(staged, for: Self.whatsApp) == staged)
  }

  @Test func sanitizesTheName() {
    #expect(NamedFileLink.sanitize("a/b\u{0}c.pdf") == "abc.pdf")
    #expect(NamedFileLink.sanitize("  ") == "document")
  }
}
