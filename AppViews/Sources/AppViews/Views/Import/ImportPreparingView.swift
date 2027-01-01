//
//  ImportPreparingView.swift
//  AppViews
//

import SwiftUI

/// What the add document sheet shows while the picked files become drafts.
public struct ImportPreparingView: View {
  public init() {}

  public var body: some View {
    NavigationStack {
      ProgressView()
        .controlSize(.large)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(Text(.app(.documentAdd)))
        .navigationBarTitleDisplayMode(.inline)
    }
    .interactiveDismissDisabled()
  }
}
