import Foundation
import Persistence
import Testing

@testable import AppShared

@Suite("Import state machine")
struct ImportStateMachineTests {
  typealias State = PendingImportRecord.State

  private static let failure = ImportFailure(
    kind: .http, message: "Bad Request", status: 400, serverReached: true)
  private static let now = Date(timeIntervalSinceReferenceDate: 5000)

  private static let transitions: [ImportTransition] = [
    .enqueue, .beginUpload(filename: "a.pdf"), .resend(filename: "a.pdf"),
    .accept(taskUUID: UUID()), .adopt(taskUUID: UUID()),
    .postpone(ImportFailure(kind: .connectivity, serverReached: false)), .fail(failure),
    .consume(documentID: 4, duplicateOf: nil), .reject(failure, duplicateOf: nil), .retry, .edit,
  ]

  private func record(_ state: State) -> PendingImportRecord {
    var record = PendingImportRecord(
      serverId: UUID(), origin: .app, createdAt: Date(timeIntervalSinceReferenceDate: 1000))
    record.state = state
    return record
  }

  private func applying(_ transition: ImportTransition, to state: State) throws
    -> PendingImportRecord
  {
    var record = record(state)
    try ImportStateMachine.apply(transition, to: &record, now: Self.now)
    return record
  }

  @Test("The happy path runs from draft to consumed")
  func happyPath() throws {
    var record = record(.draft)
    let task = UUID()
    for transition: ImportTransition in [
      .enqueue, .beginUpload(filename: "a.pdf"), .accept(taskUUID: task),
      .consume(documentID: 12, duplicateOf: nil),
    ] {
      try ImportStateMachine.apply(transition, to: &record, now: Self.now)
    }
    #expect(record.state == .consumed)
    #expect(record.taskUuid == task)
    #expect(record.documentId == 12)
    #expect(record.attemptCount == 1)
    #expect(record.uploadFilename == "a.pdf")
    #expect(record.finishedAt == Self.now)
    #expect(record.heartbeatAt == nil)
  }

  @Test(
    "Every transition is accepted from its source states and rejected from all others",
    arguments: transitions)
  func legality(transition: ImportTransition) {
    let sources = ImportStateMachine.sources(of: transition)
    for state in State.allCases {
      var record = record(state)
      let before = record
      if sources.contains(state) {
        #expect(throws: Never.self) {
          try ImportStateMachine.apply(transition, to: &record, now: Self.now)
        }
      } else {
        #expect(throws: ImportTransitionError.illegal(transition: transition.name, from: state)) {
          try ImportStateMachine.apply(transition, to: &record, now: Self.now)
        }
        #expect(record == before)
      }
    }
  }

  @Test("The table of legal transitions is the documented one")
  func table() {
    func sources(_ transition: ImportTransition) -> Set<State> {
      ImportStateMachine.sources(of: transition)
    }
    #expect(sources(.enqueue) == [.draft])
    #expect(sources(.beginUpload(filename: "")) == [.queued])
    #expect(sources(.accept(taskUUID: nil)) == [.uploading])
    #expect(sources(.resend(filename: "")) == [.uploading])
    #expect(sources(.adopt(taskUUID: UUID())) == [.uploading])
    #expect(sources(.postpone(Self.failure)) == [.uploading, .accepted])
    #expect(sources(.fail(Self.failure)) == [.uploading])
    #expect(sources(.consume(documentID: 1, duplicateOf: nil)) == [.uploading, .accepted])
    #expect(sources(.reject(Self.failure, duplicateOf: nil)) == [.accepted])
    #expect(sources(.retry) == [.failed, .rejected])
    #expect(sources(.edit) == [.queued, .failed, .rejected])
    // Nothing leaves `consumed`.
    #expect(Self.transitions.allSatisfy { !sources($0).contains(.consumed) })
  }

  @Test("A failure records its kind, message, status and whether the server was reached")
  func failureIsRecorded() throws {
    let failed = try applying(.fail(Self.failure), to: .uploading)
    #expect(failed.state == .failed)
    #expect(failed.errorKind == .http)
    #expect(failed.errorMessage == "Bad Request")
    #expect(failed.errorStatus == 400)
    #expect(failed.serverReached == true)
  }

  @Test("A postponed upload is queued again in its old place")
  func postponeKeepsPlace() throws {
    var record = record(.draft)
    try ImportStateMachine.apply(.enqueue, to: &record, now: Self.now)
    try ImportStateMachine.apply(
      .beginUpload(filename: "a.pdf"), to: &record, now: Self.now.addingTimeInterval(10))
    try ImportStateMachine.apply(
      .postpone(ImportFailure(kind: .unauthorized, serverReached: true)), to: &record,
      now: Self.now.addingTimeInterval(20))

    #expect(record.state == .queued)
    #expect(record.queuedAt == Self.now)
    #expect(record.errorKind == .unauthorized)
  }

  @Test("Retry and edit keep an unknown outcome, and so does the next upload until it is sent")
  func errorSurvivesRetry() throws {
    var record = record(.queued)
    let later = Self.now.addingTimeInterval(60)
    for transition: ImportTransition in [
      .beginUpload(filename: "a.pdf"),
      .fail(ImportFailure(kind: .unknownOutcome, serverReached: true)),
    ] {
      try ImportStateMachine.apply(transition, to: &record, now: Self.now)
    }

    try ImportStateMachine.apply(.edit, to: &record, now: Self.now)
    #expect(record.state == .draft)
    try ImportStateMachine.apply(.enqueue, to: &record, now: Self.now)
    #expect(record.errorKind == .unknownOutcome)

    // Fails before the server was asked about the first attempt.
    try ImportStateMachine.apply(.beginUpload(filename: "b.pdf"), to: &record, now: later)
    try ImportStateMachine.apply(
      .postpone(ImportFailure(kind: .connectivity, message: "offline", serverReached: false)),
      to: &record, now: later)
    #expect(record.errorKind == .unknownOutcome)
    #expect(record.errorMessage == "offline")
    #expect(record.serverReached == true)
    #expect(record.uploadFilename == "a.pdf")
    #expect(record.uploadStartedAt == Self.now)

    try ImportStateMachine.apply(.beginUpload(filename: "b.pdf"), to: &record, now: later)
    try ImportStateMachine.apply(.resend(filename: "b.pdf"), to: &record, now: later)
    #expect(record.errorKind == nil)
    #expect(record.serverReached == nil)
    #expect(record.attemptCount == 3)
    #expect(record.uploadFilename == "b.pdf")
    #expect(record.uploadStartedAt == later)
  }

  @Test("A rejected duplicate records the existing document; a retry clears the task")
  func rejectedDuplicate() throws {
    var record = record(.accepted)
    record.taskUuid = UUID()
    try ImportStateMachine.apply(
      .reject(ImportFailure(kind: .duplicate, serverReached: true), duplicateOf: 31),
      to: &record, now: Self.now)
    #expect(record.state == .rejected)
    #expect(record.duplicateOf == 31)
    #expect(record.finishedAt == Self.now)

    try ImportStateMachine.apply(.retry, to: &record, now: Self.now)
    #expect(record.state == .queued)
    #expect(record.taskUuid == nil)
    #expect(record.finishedAt == nil)
  }

  @Test("A document found for a lost answer consumes the import from uploading")
  func consumeFromUploading() throws {
    let record = try applying(.consume(documentID: 8, duplicateOf: 3), to: .uploading)
    #expect(record.state == .consumed)
    #expect(record.documentId == 8)
    #expect(record.duplicateOf == 3)
    #expect(record.seenAt == nil)
  }
}

extension ImportTransition: CustomTestStringConvertible {
  public var testDescription: String { name }
}
