//
//  ShareTargetTests.swift
//  AppShared
//

import Testing

@testable import AppShared

@Suite(.bug("https://github.com/paulgessinger/swift-paperless/issues/889", id: 889))
struct ShareTargetTests {
  private static let whatsApp = "net.whatsapp.WhatsApp.ShareExtension"

  @Test func whatsAppGetsHyphensForDashes() {
    #expect(
      ShareTarget.replacementName(
        for: "2026-01-01 Müller — 請求書  1–2 🎉.pdf", activityType: Self.whatsApp)
        == "2026-01-01 Müller - 請求書  1-2 🎉.pdf")
    #expect(ShareTarget.replacementName(for: "Müller.pdf", activityType: Self.whatsApp) == nil)
  }

  @Test(arguments: [nil, "com.apple.UIKit.activity.AirDrop", "com.apple.UIKit.activity.Mail"])
  func otherTargetsKeepTheName(activityType: String?) {
    #expect(ShareTarget.replacementName(for: "A — B.pdf", activityType: activityType) == nil)
  }
}
