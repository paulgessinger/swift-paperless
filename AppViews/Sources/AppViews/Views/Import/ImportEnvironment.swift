//
//  ImportEnvironment.swift
//  AppViews
//

import AppShared
import SwiftUI

extension EnvironmentValues {
  /// The process's import queue. `nil` where the database is the in-memory
  /// fallback, which takes no imports.
  @Entry public var importQueue: ImportQueue?

  /// Closes the share sheet and leaves its documents as drafts for the app.
  /// `nil` in the app.
  @Entry var keepImportsForApp: (() -> Void)?
}
