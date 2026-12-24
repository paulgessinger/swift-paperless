import Foundation
import GRDB
import Testing

@testable import Persistence

@Suite("Opening a locked database")
struct DatabaseOpenLockTests {
  @Test("Opening waits for another connection to release the file")
  func waitsForLock() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("open-lock-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("swift-paperless.sqlite")
    _ = try Persistence.Database(path: path)

    // Keeps the whole file locked until the connection closes.
    var configuration = Configuration()
    configuration.prepareDatabase { db in
      try db.execute(sql: "PRAGMA locking_mode = EXCLUSIVE")
    }
    let holder = try DatabaseQueue(path: path.path, configuration: configuration)
    try await holder.write { try $0.execute(sql: "CREATE TABLE lock_holder (id INTEGER)") }
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { try? holder.close() }

    _ = try Persistence.Database(path: path)
  }
}
