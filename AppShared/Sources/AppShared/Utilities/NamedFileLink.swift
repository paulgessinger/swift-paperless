//
//  NamedFileLink.swift
//  AppShared
//

import Foundation

/// A stored document file under the name a user would recognise. Canonical
/// store paths don't say what a file is, and the share sheet, Files and
/// QuickLook all go by the name's extension.
public enum NamedFileLink {
  /// Hardlinks `canonical` as `name` into a fresh subdirectory of `directory`,
  /// or returns `nil` when that fails.
  ///
  /// The link shares an inode with the canonical blob, so there is no data
  /// copy, and it keeps the bytes it was made from when the store later
  /// replaces the file by rename. The fresh subdirectory means no collision
  /// logic. The OS purges the default, `NSTemporaryDirectory()`, so no cleanup
  /// is needed there.
  public static func stage(
    _ canonical: URL, as name: String,
    in directory: URL = FileManager.default.temporaryDirectory
  ) -> URL? {
    do {
      let subdir =
        directory
        .appendingPathComponent("Share-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: subdir, withIntermediateDirectories: true)
      let dest = subdir.appendingPathComponent(sanitize(name))
      try FileManager.default.linkItem(at: canonical, to: dest)
      return dest
    } catch {
      return nil
    }
  }

  /// Bundle id prefixes of the apps that get an ASCII file name.
  private static let asciiNameApps = [
    // Sending to WhatsApp was reported to fail with em dashes in the name. The
    // prefix is assumed to match its share extension.
    "net.whatsapp."
  ]

  /// The file to hand to the app behind `activityType`: `staged`, or a link to
  /// it with an ASCII name for the apps that need one. It stays `staged` when
  /// the link can't be made, for example because the ASCII name is too long.
  ///
  /// `activityType` is the raw value of the `UIActivity.ActivityType`, which
  /// for a share extension is its bundle id.
  public static func link(_ staged: URL, for activityType: String?) -> URL {
    guard let activityType, asciiNameApps.contains(where: activityType.hasPrefix) else {
      return staged
    }
    let name = staged.lastPathComponent
    let latin = name.applyingTransform(
      StringTransform("NFC; Any-Latin; Latin-ASCII"), reverse: false)
    let ascii = (latin ?? name).filter(\.isASCII)
    return ascii == name ? staged : stage(staged, as: ascii) ?? staged
  }

  static func sanitize(_ name: String) -> String {
    let invalid = CharacterSet(charactersIn: "/\0").union(.controlCharacters)
    let scrubbed = name.components(separatedBy: invalid).joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return scrubbed.isEmpty ? "document" : scrubbed
  }
}
