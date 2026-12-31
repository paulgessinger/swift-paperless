//
//  ShareTarget.swift
//  AppShared
//

import Foundation

/// Adjustments to a shared file's name for the app that receives it.
public enum ShareTarget {
  /// Bundle id prefixes of the apps that get hyphens for the dashes in a file
  /// name.
  private static let hyphenOnlyApps = [
    // Sending to WhatsApp was reported to fail with em dashes in the name. The
    // prefix is assumed to match its share extension.
    "net.whatsapp."
  ]

  /// The name to give the app behind `activityType` instead of `name`, or
  /// `nil` when it should get `name` as it is.
  ///
  /// `activityType` is the raw value of the `UIActivity.ActivityType`, which
  /// for a share extension is its bundle id.
  public static func replacementName(for name: String, activityType: String?) -> String? {
    guard let activityType, hyphenOnlyApps.contains(where: activityType.hasPrefix) else {
      return nil
    }
    let replaced = String(name.map { "—–".contains($0) ? "-" : $0 })
    return replaced == name ? nil : replaced
  }
}
