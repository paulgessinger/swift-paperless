//
//  ServerThemeTint.swift
//  AppViews
//

import Common
import SwiftUI
import UIKit

extension EnvironmentValues {
  /// The server's theme color as adjusted for the current appearance, or `nil`
  /// when none is set and the app's own accent color applies.
  @Entry public var serverTint: Color?

  /// Text and icon color for fills of the tint: white, or black when the tint
  /// is too light for white to read on it.
  @Entry public var onTint: Color = .white
}

extension View {
  /// Tints this view with the web UI's theme color (`#rrggbb`). Without one,
  /// `fallback` is used, and with no fallback the app's own accent color stays.
  ///
  /// Each appearance gets a variant with at least 3:1 contrast against its
  /// background. Sets the tint, `Color.accentColor`, and the `serverTint` and
  /// `onTint` environment values.
  public func serverThemeTint(_ hex: String?, fallback: Color? = nil) -> some View {
    let theme = hex.flatMap(RGBColor.init(hex:)).map(ThemeColors.init)
    let color = theme?.tint ?? fallback
    return
      self
      .tint(color)
      .accentColor(color)
      .environment(\.serverTint, theme?.tint)
      .environment(\.onTint, theme?.onTint ?? .white)
  }
}

private struct ThemeColors {
  let tint: Color
  let onTint: Color

  init(_ base: RGBColor) {
    let light = base.readable(on: .white)
    let dark = base.readable(on: .black)
    tint = Self.dynamic(light, dark)
    onTint = Self.dynamic(Self.text(on: light), Self.text(on: dark))
  }

  private static func text(on fill: RGBColor) -> RGBColor {
    fill.contrastRatio(to: .white) >= fill.contrastRatio(to: .black) ? .white : .black
  }

  private static func dynamic(_ light: RGBColor, _ dark: RGBColor) -> Color {
    Color(
      uiColor: UIColor { traits in
        let rgb = traits.userInterfaceStyle == .dark ? dark : light
        return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
      })
  }
}
