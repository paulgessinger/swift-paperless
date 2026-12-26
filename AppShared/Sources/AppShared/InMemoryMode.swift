//
//  InMemoryMode.swift
//  AppShared
//
//  Keeping nothing cached from the servers on the device: which mode a process
//  runs in, and where its files go.
//

import Common
import Foundation
import Nuke
import os

/// The app-wide mode in which the cache lives in memory and only the servers
/// and their settings are stored on the device.
///
/// The app and the Share Extension open the same database file, so they have to
/// agree: one still caching to the file would put back what the other removed.
/// The app therefore applies the user's choice only when it launches and records
/// it, and the extension follows the record.
///
/// The app still needs files while a document is open or shared. It keeps them
/// in a directory of its own under the temporary directory, removes them when it
/// goes to the background, and removes what a killed process left at the next
/// launch. The extension caches no files and removes what earlier shares left in
/// its own temporary directory.
public enum InMemoryMode {
  /// The mode to open the database in.
  ///
  /// - Parameter isApp: whether this process decides, by applying the user's
  ///   choice, or follows.
  static func resolve(settings: SettingsStore, isApp: Bool) -> Bool {
    // The other process may have written since these were read.
    settings.invalidate()
    guard isApp else { return settings[.keepsCacheInMemoryInEffect] }
    let requested = settings[.keepsCacheInMemory]
    if settings[.keepsCacheInMemoryInEffect] != requested {
      settings[.keepsCacheInMemoryInEffect] = requested
    }
    return requested
  }

  // MARK: - Files

  /// The directory in the temporary directory where the upload shortcut puts
  /// its file, which it removes itself. The file can be there before the
  /// process's stack is, so ``leftovers(keepsCacheInMemory:container:temporary:)``
  /// passes over it.
  public static let shortcutUploadsDirectoryName = "PaperlessShortcutUploads"

  private static let directoryPrefix = "InMemoryMode-"

  /// The named links to previewed files under a content store's root.
  static func previews(in root: URL) -> URL {
    root.appendingPathComponent("Previews", isDirectory: true)
  }

  /// The store for this process's files, in a new directory.
  static func makeContentStore(
    in temporary: URL = FileManager.default.temporaryDirectory
  ) throws -> ContentStore {
    let root = temporary.appendingPathComponent(
      directoryPrefix + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return try ContentStore(root: root, isTemporary: true)
  }

  /// What earlier processes left on disk that the mode does not allow. Outside
  /// the mode, only the mode's own directories.
  ///
  /// Call it before this process writes files of its own: everything else in
  /// `temporary` counts as left over.
  ///
  /// - Parameter container: the app-group container, or `nil` to leave it alone.
  static func leftovers(
    keepsCacheInMemory: Bool, container: URL?,
    temporary: URL = FileManager.default.temporaryDirectory
  ) -> [URL] {
    let files =
      ((try? FileManager.default.contentsOfDirectory(
        at: temporary, includingPropertiesForKeys: nil)) ?? [])
      .filter { $0.lastPathComponent != shortcutUploadsDirectoryName }
    guard keepsCacheInMemory else {
      return files.filter { $0.lastPathComponent.hasPrefix(directoryPrefix) }
    }
    guard let container else { return files }
    // Named one by one: the container also holds the database and whatever else
    // is not a cache.
    return files + [
      AppGroup.Layout.contentStore(in: container),
      AppGroup.Layout.legacyContentStore(in: container),
      AppGroup.Layout.thumbnailVariants(in: container),
      AppGroup.Layout.legacyThumbnailCache(in: container),
    ]
  }

  /// Failures are logged and tried again at the next launch.
  static func remove(_ files: [URL]) {
    for file in files where FileManager.default.fileExists(atPath: file.path) {
      do {
        try FileManager.default.removeItem(at: file)
      } catch {
        Logger.shared.error("Removing a leftover file failed: \(error)")
      }
    }
  }

  /// Empty the response caches and keep new responses in memory only.
  /// Sessions take the shared cache when they are made, so call it first.
  static func keepResponsesInMemory() {
    URLCache.shared.removeAllCachedResponses()
    DataLoader.sharedUrlCache.removeAllCachedResponses()
    DataLoader.sharedUrlCache.diskCapacity = 0
    URLCache.shared = URLCache(memoryCapacity: 10_000_000, diskCapacity: 0)
  }
}
