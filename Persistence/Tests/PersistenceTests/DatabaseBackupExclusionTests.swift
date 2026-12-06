import Foundation
import Testing

@testable import Persistence

@Suite("Database backup exclusion")
struct DatabaseBackupExclusionTests {
  @Test("Opening a database excludes its directory from backup")
  func directoryIsExcluded() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "DatabaseBackupExclusionTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try Persistence.Database(path: directory.appendingPathComponent("test.sqlite"))

    let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(values.isExcludedFromBackup == true)
  }

  @Test("Opening a database excludes an existing directory from backup")
  func existingDirectoryIsExcluded() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "DatabaseBackupExclusionTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    #expect(
      try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        == false)

    _ = try Persistence.Database(path: directory.appendingPathComponent("test.sqlite"))

    // Fresh URL: resource values are cached per URL instance.
    let reread = URL(fileURLWithPath: directory.path, isDirectory: true)
    #expect(
      try reread.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
  }
}
