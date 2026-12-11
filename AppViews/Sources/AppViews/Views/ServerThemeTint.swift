//
//  ServerThemeTint.swift
//  AppViews
//

import Common
import SwiftUI
import UIKit

extension View {
  /// Tints this view with the theme color set in the server's web UI, so the
  /// app matches it. Without one (`nil`, or not a `#rrggbb` color), `fallback`
  /// is used, and with no fallback the app's own accent color stays.
  ///
  /// Web UI colors are picked for its navigation bar and are often too light
  /// for text on a white background, or too dark on black, so each appearance
  /// gets a variant adjusted to at least 3:1 contrast against its background.
  ///
  /// Sets both the tint and `Color.accentColor`, which many views read
  /// directly.
  public func serverThemeTint(_ hex: String?, fallback: Color? = nil) -> some View {
    let color = hex.flatMap(RGBColor.init(hex:)).map(dynamicTint) ?? fallback
    return
      self
      .tint(color)
      .accentColor(color)
  }
}

private func dynamicTint(_ base: RGBColor) -> Color {
  let light = base.readable(on: .white)
  let dark = base.readable(on: .black)
  return Color(
    uiColor: UIColor { traits in
      let rgb = traits.userInterfaceStyle == .dark ? dark : light
      return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    })
}
