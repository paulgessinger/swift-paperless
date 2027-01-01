//
//  ImportTooLargeNotice.swift
//  AppViews
//

import SwiftUI

/// In place of a preview the process has too little memory for. In the share
/// sheet it offers to keep the document for the app, which has more.
struct ImportTooLargeNotice: View {
  @Environment(\.keepImportsForApp) private var keepForApp

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: "doc.text.image")
        .font(.system(size: 40))
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text(.imports(.previewTooLargeTitle))
        .font(.headline)
      if let keepForApp {
        Text(.imports(.previewTooLargeMessage))
          .font(.subheadline)
          .foregroundStyle(.secondary)
        Button(String(localized: .imports(.keepForLater)), action: keepForApp)
          .buttonStyle(.bordered)
      }
    }
    .multilineTextAlignment(.center)
    .padding(.horizontal, 32)
    .frame(maxWidth: .infinity, minHeight: 240)
  }
}
