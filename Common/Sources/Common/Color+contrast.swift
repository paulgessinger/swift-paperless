//
//  Color+contrast.swift
//  Common
//

import SwiftUI

/// An sRGB color as components in `0...1`, for contrast calculations that
/// don't depend on a platform color type.
public struct RGBColor: Equatable, Sendable {
  public var red: Double
  public var green: Double
  public var blue: Double

  public init(red: Double, green: Double, blue: Double) {
    self.red = red
    self.green = green
    self.blue = blue
  }

  public static let white = RGBColor(red: 1, green: 1, blue: 1)
  public static let black = RGBColor(red: 0, green: 0, blue: 0)

  /// `#rrggbb`, with or without the `#`; `nil` for anything else.
  public init?(hex: String) {
    var string = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if string.hasPrefix("#") { string.removeFirst() }
    guard string.count == 6, string.allSatisfy(\.isHexDigit),
      let value = UInt32(string, radix: 16)
    else { return nil }
    red = Double((value >> 16) & 0xFF) / 255
    green = Double((value >> 8) & 0xFF) / 255
    blue = Double(value & 0xFF) / 255
  }

  /// WCAG 2 relative luminance.
  public var relativeLuminance: Double {
    func linear(_ c: Double) -> Double {
      c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
  }

  /// WCAG 2 contrast ratio between the two colors, from 1 to 21.
  public func contrastRatio(to other: RGBColor) -> Double {
    let a = relativeLuminance
    let b = other.relativeLuminance
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
  }

  /// This color mixed with `other`, `fraction` of the way towards it.
  public func mixed(with other: RGBColor, by fraction: Double) -> RGBColor {
    RGBColor(
      red: red + (other.red - red) * fraction,
      green: green + (other.green - green) * fraction,
      blue: blue + (other.blue - blue) * fraction)
  }

  /// This color, darkened towards black or lightened towards white in 5 %
  /// steps until it reaches `minimumContrast` against `background`. A color
  /// that already does is returned unchanged.
  ///
  /// The direction is away from `background`: darker on a light background,
  /// lighter on a dark one. The default of 3:1 is the WCAG minimum for user
  /// interface components and large text.
  public func readable(on background: RGBColor, minimumContrast: Double = 3) -> RGBColor {
    let target: RGBColor = background.relativeLuminance > 0.5 ? .black : .white
    for step in 0...20 {
      let candidate = mixed(with: target, by: Double(step) / 20)
      if candidate.contrastRatio(to: background) >= minimumContrast {
        return candidate
      }
    }
    return target
  }

  public var color: Color {
    Color(.sRGB, red: red, green: green, blue: blue)
  }
}
