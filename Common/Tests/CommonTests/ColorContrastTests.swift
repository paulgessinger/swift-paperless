//
//  ColorContrastTests.swift
//  Common
//

import Testing

@testable import Common

@Suite struct ColorContrastTests {
  @Test func parsesHex() throws {
    let color = try #require(RGBColor(hex: "#ff8000"))
    #expect(color.red == 1)
    #expect(abs(color.green - 128.0 / 255) < 1e-9)
    #expect(color.blue == 0)

    #expect(RGBColor(hex: "17541F") != nil)
    #expect(RGBColor(hex: "") == nil)
    #expect(RGBColor(hex: "#fff") == nil)
    #expect(RGBColor(hex: "#gggggg") == nil)
  }

  @Test func contrastRatioMatchesWCAG() {
    #expect(abs(RGBColor.white.contrastRatio(to: .black) - 21) < 1e-9)
    #expect(abs(RGBColor.white.contrastRatio(to: .white) - 1) < 1e-9)
  }

  @Test("A color with enough contrast is kept")
  func keepsReadableColor() throws {
    // The web UI's default green.
    let green = try #require(RGBColor(hex: "#17541f"))
    #expect(green.readable(on: .white) == green)
  }

  @Test("A light color is darkened on white and kept on black")
  func darkensLightColor() throws {
    let mint = try #require(RGBColor(hex: "#a8e4b6"))
    #expect(mint.contrastRatio(to: .white) < 3)

    let onWhite = mint.readable(on: .white)
    #expect(onWhite != mint)
    #expect(onWhite.contrastRatio(to: .white) >= 3)
    #expect(onWhite.relativeLuminance < mint.relativeLuminance)

    #expect(mint.readable(on: .black) == mint)
  }

  @Test("A dark color is lightened on black")
  func lightensDarkColor() throws {
    let navy = try #require(RGBColor(hex: "#101030"))
    let onBlack = navy.readable(on: .black)
    #expect(onBlack.contrastRatio(to: .black) >= 3)
    #expect(onBlack.relativeLuminance > navy.relativeLuminance)
  }
}
