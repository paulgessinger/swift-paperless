//
//  ShareTargetTests.swift
//  AppShared
//

import Foundation
import Testing

@testable import AppShared

@Suite(.bug("https://github.com/paulgessinger/swift-paperless/issues/889", id: 889))
struct ShareTargetTests {
  private static let name = "2026-01-01 Test — Short — Name.pdf"

  @Test(arguments: [
    "net.whatsapp.WhatsApp.ShareExtension", "net.whatsapp.WhatsAppSMB.ShareExtension",
  ])
  func whatsAppGetsAnASCIIName(activityType: String) {
    #expect(
      ShareTarget.replacementName(for: Self.name, activityType: activityType)
        == "2026-01-01 Test - Short - Name.pdf")
    #expect(ShareTarget.replacementName(for: "Plain.pdf", activityType: activityType) == nil)
  }

  @Test(arguments: [nil, "com.apple.UIKit.activity.AirDrop", "com.apple.UIKit.activity.Mail"])
  func otherTargetsKeepTheName(activityType: String?) {
    #expect(ShareTarget.replacementName(for: Self.name, activityType: activityType) == nil)
  }

  @Test(arguments: [
    ("2026-01-01 Rechnung für Müller.pdf", "2026-01-01 Rechnung fur Muller.pdf"),
    ("Fu\u{308}r Straße.pdf", "Fur Strasse.pdf"),
    ("1–2 ‘a’ b….pdf", "1-2 'a' b....pdf"),
    ("2026-01-01 Счёт.pdf", "2026-01-01 Scet.pdf"),
    ("2026-01-01 🎉.pdf", "2026-01-01.pdf"),
    ("a 1⁄2.pdf", "a 1-2.pdf"),
    ("🎉.pdf", "document.pdf"),
    ("Größe", "Grosse"),
  ])
  func transliterates(name: String, expected: String) {
    #expect(ShareTarget.asciiName(name) == expected)
  }

  @Test func staysWithinTheFileNameLimit() {
    let ascii = ShareTarget.asciiName(String(repeating: "請", count: 80) + ".pdf")
    #expect(ascii.utf8.count <= 255)
    #expect(ascii.hasSuffix(".pdf"))
    #expect(ascii.utf8.allSatisfy { $0 < 0x80 })
  }
}
