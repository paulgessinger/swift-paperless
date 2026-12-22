import Foundation
import Persistence

/// Why an upload attempt or the server's task did not succeed.
public struct ImportFailure: Sendable, Equatable {
  public var kind: PendingImportRecord.ErrorKind
  public var message: String?
  /// HTTP status, for ``PendingImportRecord/ErrorKind/http``.
  public var status: Int?
  /// Whether the attempt reached the server. `true` for an unknown outcome:
  /// a body that may have arrived is treated like one that did.
  public var serverReached: Bool

  public init(
    kind: PendingImportRecord.ErrorKind, message: String? = nil, status: Int? = nil,
    serverReached: Bool
  ) {
    self.kind = kind
    self.message = message
    self.status = status
    self.serverReached = serverReached
  }
}

/// A step in a pending import's life. The path without a failure is
/// `draft → queued → uploading → accepted → consumed`;
/// ``ImportStateMachine/sources(of:)`` lists where each step may start.
public enum ImportTransition: Sendable, Equatable {
  /// The user saved the draft.
  case enqueue
  /// A process takes it to send it under `filename`. After an unknown outcome
  /// the row keeps that error and the last attempt's filename and start, which
  /// the check for its arrival needs, until ``resend(filename:)``.
  case beginUpload(filename: String)
  /// The server does not have the last attempt, whose outcome was unknown, so
  /// it is sent again under `filename`.
  case resend(filename: String)
  /// The server took the upload. `taskUUID` is `nil` for a server that does
  /// not name the task.
  case accept(taskUUID: UUID?)
  /// A task the server is running may be the one of the last attempt, whose
  /// outcome is unknown. It stays recorded as unknown until the task ends.
  case adopt(taskUUID: UUID)
  /// The attempt changed nothing on the server and is made again without the
  /// user: the server was not reached, or it wants a sign-in first. From
  /// `accepted` when an adopted task was not this import's.
  case postpone(ImportFailure)
  /// The attempt failed and waits for the user.
  case fail(ImportFailure)
  /// The server created the document. From `uploading` when a check finds the
  /// document of an upload whose answer was lost.
  case consume(documentID: UInt, duplicateOf: UInt?)
  /// The server's task ended without a document.
  case reject(ImportFailure, duplicateOf: UInt?)
  /// The user asked to send it again.
  case retry
  /// The user takes it back to edit it.
  case edit

  var name: String {
    switch self {
    case .enqueue: "enqueue"
    case .beginUpload: "beginUpload"
    case .resend: "resend"
    case .accept: "accept"
    case .adopt: "adopt"
    case .postpone: "postpone"
    case .fail: "fail"
    case .consume: "consume"
    case .reject: "reject"
    case .retry: "retry"
    case .edit: "edit"
    }
  }
}

public enum ImportTransitionError: Error, Equatable {
  /// The transition does not apply in the import's state.
  case illegal(transition: String, from: PendingImportRecord.State)
  /// Only a draft's metadata and files can change.
  case notADraft(PendingImportRecord.State)
}

public enum ImportStateMachine {
  /// The states `transition` may start from.
  public static func sources(of transition: ImportTransition) -> Set<PendingImportRecord.State> {
    switch transition {
    case .enqueue: [.draft]
    case .beginUpload: [.queued]
    case .resend, .accept, .adopt, .fail: [.uploading]
    case .postpone: [.uploading, .accepted]
    case .consume: [.uploading, .accepted]
    case .reject: [.accepted]
    case .retry: [.failed, .rejected]
    case .edit: [.queued, .failed, .rejected]
    }
  }

  /// Applies `transition` to `record`, or throws
  /// ``ImportTransitionError/illegal(transition:from:)`` and leaves it as it is.
  ///
  /// The last error stays on the row through `retry`, `edit` and `enqueue`:
  /// the next upload reads it to decide whether to ask the server first if an
  /// earlier attempt arrived. `beginUpload` clears any but an unknown outcome,
  /// which stays until the server was asked, whatever fails before that.
  public static func apply(
    _ transition: ImportTransition, to record: inout PendingImportRecord, now: Date = .now
  ) throws(ImportTransitionError) {
    guard sources(of: transition).contains(record.state) else {
      throw .illegal(transition: transition.name, from: record.state)
    }
    record.updatedAt = now
    switch transition {
    case .enqueue, .retry:
      record.state = .queued
      // A retry goes to the back of its server's queue.
      record.queuedAt = now
      record.finishedAt = nil
      record.taskUuid = nil
    case .beginUpload(let filename):
      record.state = .uploading
      record.heartbeatAt = now
      record.attemptCount += 1
      if record.errorKind != .unknownOutcome {
        startSending(filename, now: now, on: &record)
      }
    case .resend(let filename):
      startSending(filename, now: now, on: &record)
    case .accept(let taskUUID):
      record.state = .accepted
      record.acceptedAt = now
      record.heartbeatAt = nil
      record.taskUuid = taskUUID
      set(nil, on: &record)
    case .adopt(let taskUUID):
      record.state = .accepted
      record.acceptedAt = now
      record.heartbeatAt = nil
      record.taskUuid = taskUUID
      set(ImportFailure(kind: .unknownOutcome, serverReached: true), on: &record)
    case .postpone(let failure):
      // `queuedAt` stays, so it keeps its place.
      record.state = .queued
      record.heartbeatAt = nil
      record.taskUuid = nil
      setAttemptFailure(failure, on: &record)
    case .fail(let failure):
      record.state = .failed
      record.heartbeatAt = nil
      setAttemptFailure(failure, on: &record)
    case .consume(let documentID, let duplicateOf):
      record.state = .consumed
      record.heartbeatAt = nil
      record.documentId = documentID
      record.duplicateOf = duplicateOf
      record.finishedAt = now
      record.seenAt = nil
      set(nil, on: &record)
    case .reject(let failure, let duplicateOf):
      record.state = .rejected
      record.duplicateOf = duplicateOf
      record.finishedAt = now
      record.seenAt = nil
      set(failure, on: &record)
    case .edit:
      record.state = .draft
      record.queuedAt = nil
      record.finishedAt = nil
      record.taskUuid = nil
    }
  }

  private static func startSending(
    _ filename: String, now: Date, on record: inout PendingImportRecord
  ) {
    record.uploadStartedAt = now
    record.uploadFilename = filename
    set(nil, on: &record)
  }

  /// A failure while the last attempt's outcome is unknown does not settle it.
  private static func setAttemptFailure(
    _ failure: ImportFailure, on record: inout PendingImportRecord
  ) {
    var failure = failure
    if record.errorKind == .unknownOutcome {
      failure.kind = .unknownOutcome
      failure.serverReached = true
    }
    set(failure, on: &record)
  }

  private static func set(_ failure: ImportFailure?, on record: inout PendingImportRecord) {
    record.errorKind = failure?.kind
    record.errorMessage = failure?.message
    record.errorStatus = failure?.status
    record.serverReached = failure?.serverReached
  }
}
