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
}
