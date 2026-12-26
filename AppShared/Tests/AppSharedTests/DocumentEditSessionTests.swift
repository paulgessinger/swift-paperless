import Common
import CommonTestSupport
import DataModel
import Foundation
import Networking
import Persistence
import Testing

@testable import AppShared

@MainActor
@Suite struct DocumentEditSessionTests {
  /// Counts document updates, and can hold one until its task is cancelled.
  private actor Updates {
    private(set) var count = 0
    private var stalls = false

    func stall() { stalls = true }

    func received(_ request: String) async {
      guard request == "updateDocument" else { return }
      count += 1
      while stalls, !Task.isCancelled { await Task.yield() }
    }
  }

  private let updates = Updates()

  private func makeHarness(remote: [Document]) async throws -> StoreHarness {
    let harness = try await StoreHarness.make()
    for document in remote { try await harness.transient.update(document: document) }
    harness.transient.onRequest = { [updates] in await updates.received($0) }
    return harness
  }

  @Test("Collected edits reach the server in one request")
  func collectsEdits() async throws {
    let harness = try await makeHarness(remote: [document(1)])
    let session = DocumentEditSession(collectsEdits: true)
    session.open(document(1))

    try await session.edit(1, in: harness.store) { $0.title = "edited" }
    try await session.edit(1, in: harness.store) { $0.tags = [4] }
    #expect(session.hasUnsavedChanges)
    #expect(await updates.count == 0)

    try await session.save(in: harness.store)

    #expect(await updates.count == 1)
    #expect(!session.hasUnsavedChanges)
    #expect(session.draft(for: 1)?.saved.title == "edited")
    #expect(try await harness.transient.document(id: 1)?.tags == [4])
  }

  @Test("A failed save keeps the edits, and doesn't undo the documents saved before it")
  func failedSaveKeepsEdits() async throws {
    // The server doesn't have document 2.
    let harness = try await makeHarness(remote: [document(1)])
    let session = DocumentEditSession(collectsEdits: true)
    for id in [1, 2] as [UInt] {
      session.open(document(id))
      try await session.edit(id, in: harness.store) { $0.title = "edited" }
    }

    await #expect(throws: RequestError.self) { try await session.save(in: harness.store) }

    #expect(!session.isSaving)
    #expect(session.draft(for: 1)?.hasChanges == false)
    #expect(session.draft(for: 2)?.edited.title == "edited")
    #expect(session.hasUnsavedChanges)
  }

  @Test("Without collecting, an edit is saved right away and undone if that fails")
  func savesImmediately() async throws {
    let harness = try await makeHarness(remote: [document(1)])
    let session = DocumentEditSession(collectsEdits: false)
    session.open(document(1))
    session.open(document(2))

    try await session.edit(1, in: harness.store) { $0.title = "edited" }
    #expect(try await harness.transient.document(id: 1)?.title == "edited")

    await #expect(throws: RequestError.self) {
      try await session.edit(2, in: harness.store) { $0.title = "edited" }
    }
    #expect(session.draft(for: 2)?.edited == document(2))
  }

  @Test("Everyone who waited for a save finds it finished")
  func joinedSaveIsFinished() async throws {
    let harness = try await makeHarness(remote: [document(1)])
    let session = DocumentEditSession(collectsEdits: true)
    session.open(document(1))
    try await session.edit(1, in: harness.store) { $0.title = "edited" }

    let waiting = (0..<5).map { _ in
      Task {
        try await session.save(in: harness.store)
        return session.isSaving
      }
    }

    for task in waiting { #expect(try await !task.value) }
    #expect(await updates.count == 1)
  }

  @Test("Discarding drops the edits to every document")
  func discardsEdits() async throws {
    let harness = try await makeHarness(remote: [document(1), document(2)])
    let session = DocumentEditSession(collectsEdits: true)
    for id in [1, 2] as [UInt] {
      session.open(document(id))
      try await session.edit(id, in: harness.store) { $0.title = "edited" }
    }

    session.discard()

    #expect(!session.hasUnsavedChanges)
    #expect(session.draft(for: 1)?.edited == document(1))
    #expect(session.draft(for: 2)?.edited == document(2))
    #expect(await updates.count == 0)
  }

  @Test("Discarding one document keeps the edits to the others")
  func discardsOneDocument() async throws {
    let harness = try await makeHarness(remote: [document(1)])
    let session = DocumentEditSession(collectsEdits: true)
    for id in [1, 2] as [UInt] {
      session.open(document(id))
      try await session.edit(id, in: harness.store) { $0.title = "edited" }
    }

    session.discard(2)

    #expect(session.draft(for: 1)?.edited.title == "edited")
    // The server doesn't have document 2, so a request for it would fail.
    try await session.save(in: harness.store)
    #expect(!session.hasUnsavedChanges)
    #expect(await updates.count == 1)
  }

  @Test("An edit made during a save stays unsaved")
  func editDuringSave() async throws {
    let harness = try await makeHarness(remote: [document(1)])
    let session = DocumentEditSession(collectsEdits: true)
    session.open(document(1))
    try await session.edit(1, in: harness.store) { $0.title = "edited" }
    harness.transient.onRequest = { request in
      guard request == "updateDocument" else { return }
      try? await session.edit(1, in: harness.store) { $0.asn = 7 }
    }

    try await session.save(in: harness.store)

    #expect(session.hasUnsavedChanges)
    #expect(session.draft(for: 1)?.changes == [.asn])
  }

  @Test("An edit undone during a save is unsaved again, although the answer arrives first")
  func undoDuringSave() async throws {
    let harness = try await makeHarness(remote: [document(1)])
    let session = DocumentEditSession(collectsEdits: true)
    session.open(document(1))
    try await session.edit(1, in: harness.store) { $0.title = "edited" }
    harness.transient.onRequest = { request in
      guard request == "updateDocument" else { return }
      try? await session.edit(1, in: harness.store) { $0.title = document(1).title }
      var answer = document(1)
      answer.title = "edited"
      await session.receive(answer)
    }

    try await session.save(in: harness.store)

    #expect(session.draft(for: 1)?.saved.title == "edited")
    #expect(session.draft(for: 1)?.edited.title == document(1).title)
    #expect(session.draft(for: 1)?.changes == [.title])
  }

  @Test("What someone else changed during a save doesn't become an edit")
  func serverChangeDuringSave() async throws {
    let harness = try await makeHarness(remote: [document(1)])
    let session = DocumentEditSession(collectsEdits: true)
    session.open(document(1))
    try await session.edit(1, in: harness.store) { $0.title = "edited" }
    harness.transient.onRequest = { request in
      guard request == "updateDocument" else { return }
      var other = document(1)
      other.correspondent = 2
      await session.receive(other)
      other.correspondent = 3
      _ = try? await harness.transient.update(document: other)
    }

    try await session.save(in: harness.store)

    #expect(!session.hasUnsavedChanges)
    #expect(session.draft(for: 1)?.edited.correspondent == 3)
  }

  @Test("A version received during a failed save is taken over, keeping the edits")
  func serverChangeDuringFailedSave() async throws {
    // The server doesn't have the document.
    let harness = try await makeHarness(remote: [])
    let session = DocumentEditSession(collectsEdits: true)
    session.open(document(1))
    try await session.edit(1, in: harness.store) { $0.title = "edited" }
    harness.transient.onRequest = { request in
      guard request == "updateDocument" else { return }
      var other = document(1)
      other.correspondent = 2
      await session.receive(other)
    }

    await #expect(throws: RequestError.self) { try await session.save(in: harness.store) }

    #expect(session.draft(for: 1)?.edited.correspondent == 2)
    #expect(session.draft(for: 1)?.changes == [.title])
  }

  @Test("The session names a document that still has edits")
  func unsavedDocument() async throws {
    let harness = try await makeHarness(remote: [])
    let session = DocumentEditSession(collectsEdits: true)
    for id in [1, 2] as [UInt] { session.open(document(id)) }
    #expect(session.unsavedDocument == nil)

    try await session.edit(2, in: harness.store) { $0.title = "edited" }
    session.discard(1)
    #expect(session.unsavedDocument == document(2))

    session.discard(2)
    #expect(session.unsavedDocument == nil)
  }

  @Test("Opening a document again keeps its edits")
  func reopenKeepsEdits() async throws {
    let harness = try await makeHarness(remote: [])
    let session = DocumentEditSession(collectsEdits: true)
    session.open(document(1))
    try await session.edit(1, in: harness.store) { $0.title = "edited" }

    session.open(document(1))

    #expect(session.draft(for: 1)?.edited.title == "edited")
  }

  @Test("Giving up one's own access counts as saved although the server's answer is an error")
  func losingAccess() async throws {
    let harness = try await makeHarness(remote: [])
    let session = DocumentEditSession(collectsEdits: true)
    session.open(document(1))
    try await session.edit(1, in: harness.store) { $0.owner = .user(99) }

    try await session.save(in: harness.store)

    #expect(!session.hasUnsavedChanges)
    #expect(session.draft(for: 1)?.saved.owner == .user(99))
  }

  @Test("A cancelled save ends and keeps the edits not yet sent")
  func cancelSave() async throws {
    let harness = try await makeHarness(remote: [document(1), document(2)])
    let session = DocumentEditSession(collectsEdits: true)
    for id in [1, 2] as [UInt] {
      session.open(document(id))
      try await session.edit(id, in: harness.store) { $0.title = "edited" }
    }
    await updates.stall()

    let save = Task { try await session.save(in: harness.store) }
    while await updates.count == 0 { await Task.yield() }
    #expect(session.isSaving)
    session.cancelSave()

    await #expect(throws: CancellationError.self) { try await save.value }
    #expect(!session.isSaving)
    #expect(session.draft(for: 2)?.hasChanges == true)
  }
}
