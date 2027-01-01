import Foundation
import Persistence

/// The import queue as the app and the Share Extension drive it: every user
/// action on a pending import, each followed by the work it makes possible.
///
/// The parts stay usable on their own. This only fixes the order in which a
/// row changes and the engine or the reconciler is told about it.
public final class ImportQueue: Sendable {
  public let store: ImportStore
  public let engine: ImportUploadEngine
  public let reconciler: ImportTaskReconciler

  public init(store: ImportStore, engine: ImportUploadEngine, reconciler: ImportTaskReconciler) {
    self.store = store
    self.engine = engine
    self.reconciler = reconciler
  }

  /// Uploads what is queued and follows what the server is processing. For
  /// launch, the return to the foreground, a returning network and a sign-in.
  public func resume() async {
    await engine.kick()
    await reconciler.follow()
  }

  /// Records what the system did with the uploads while the app was not
  /// running, and hands it the next ones. Returns in time for the app to give
  /// back the launch it got for it.
  public func handleBackgroundEvents(of session: ImportUploadSession) async {
    await session.waitForBackgroundEvents(limit: .seconds(5))
    await resume()
    await engine.waitUntilIdle(limit: .seconds(10))
  }

  /// Saves drafts of `serverID` for upload and starts uploading.
  public func save(_ ids: [UUID], of serverID: UUID) async throws {
    try await store.enqueue(ids, of: serverID)
    await engine.kick(for: ids)
  }

  /// Queues a failed or rejected import again and starts uploading.
  public func retry(_ id: UUID) async throws {
    try await store.retry(id)
    await engine.kick(for: [id])
  }

  /// Deletes those of `ids` that are in one of `states`, with their files, and
  /// stops their uploads.
  ///
  /// The rows go first, so an upload that is just starting finds its import
  /// gone, or is there to be stopped.
  public func discard(_ ids: [UUID], in states: Set<PendingImportRecord.State>) async throws {
    for id in try await store.discard(ids, in: states) {
      await engine.cancelUpload(id)
    }
  }

  /// Waits for the uploads running now to end, as the Share Extension does
  /// before it closes.
  public func waitForUploads() async {
    await engine.waitUntilIdle()
  }
}
