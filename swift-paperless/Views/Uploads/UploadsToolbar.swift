//
//  UploadsToolbar.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 03.05.2024.
//

import AppShared
import AppViews
import SwiftUI

/// The Uploads button of the document list, with a badge for imports that
/// failed or finished since Uploads was last opened.
struct UploadsToolbarButton: View {
  @Binding var isPresented: Bool

  @Environment(ImportActivityModel.self) private var activity: ImportActivityModel?

  private var button: some View {
    Button {
      isPresented = true
    } label: {
      Label(localized: .imports(.uploadsTitle), systemImage: "tray.and.arrow.up")
    }
    .tint(.accent)
  }

  var body: some View {
    let badge = activity?.badgeCount ?? 0
    Group {
      if #available(iOS 26.0, *) {
        // The bar clips what an item draws outside itself, and draws this.
        button.badge(badge)
      } else {
        button.overlay(alignment: .topTrailing) {
          if badge > 0 {
            Text(badge, format: .number)
              .font(.caption2.weight(.bold))
              .monospacedDigit()
              .foregroundStyle(.white)
              .padding(.horizontal, 5)
              .frame(minWidth: 17, minHeight: 17)
              .background(Capsule().fill(.red))
              .offset(x: 9, y: -8)
              .transition(.scale.combined(with: .opacity))
              .allowsHitTesting(false)
              .accessibilityHidden(true)
          }
        }
        .animation(.default, value: badge)
      }
    }
    .accessibilityLabel(Text(.imports(.uploadsTitle)))
    .accessibilityValue(
      badge > 0 ? Text(.imports(.badgeAccessibility(badge))) : Text(verbatim: ""))
  }
}
