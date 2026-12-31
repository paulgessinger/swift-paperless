//
//  ShareTarget.swift
//  AppShared
//

import Foundation

/// Adjustments to a shared file's name for the app that receives it.
public enum ShareTarget {
  /// Bundle id prefixes of the apps that get an ASCII file name. A prefix covers
  /// an app's variants and their share extensions.
  private static let asciiNameApps = [
    // WhatsApp and WhatsApp Business can fail to send a file whose name has em
    // dashes in it.
    "net.whatsapp."
  ]

  /// The name to give the app behind `activityType` instead of `name`, or
  /// `nil` when it should get `name` as it is.
  ///
  /// `activityType` is the raw value of the `UIActivity.ActivityType`, which
  /// for a share extension is its bundle id.
  public static func replacementName(for name: String, activityType: String?) -> String? {
    guard let activityType, asciiNameApps.contains(where: activityType.hasPrefix) else {
      return nil
    }
    let ascii = asciiName(name)
    return ascii == name ? nil : ascii
  }

  /// `name` in ASCII: transliterated where possible, with whatever is left
  /// dropped. The extension is kept.
  static func asciiName(_ name: String) -> String {
    let pathExtension = ascii((name as NSString).pathExtension)
    let suffix = pathExtension.isEmpty ? "" : ".\(pathExtension)"
    let stem = ascii((name as NSString).deletingPathExtension)
    // Transliteration can push the name past the file system's 255 bytes.
    let shortened = stem.prefix(255 - suffix.count).trimmingCharacters(in: .whitespaces)
    return (shortened.isEmpty ? "document" : shortened) + suffix
  }

  private static func ascii(_ string: String) -> String {
    let latin =
      string.applyingTransform(StringTransform("NFC; Any-Latin; Latin-ASCII"), reverse: false)
      ?? string
    return latin.filter(\.isASCII)
      .replacingOccurrences(of: "/", with: "-")
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
  }
}
