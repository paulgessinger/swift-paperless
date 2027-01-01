import Common
import Foundation
import Persistence

/// Why an upload attempt or the server's task did not succeed. `message` is the
/// detail the server or the system gave, if any.
///
/// Stored on the row as `errorKind`, `errorMessage` and `errorStatus`.
public enum ImportFailure: Sendable, Equatable {
  /// The device was offline or the server could not be reached. Nothing was sent.
  case connectivity(message: String? = nil)
  /// The server answered 401; the import waits for a sign-in.
  case unauthorized(message: String? = nil)
  /// The server answered with another error status.
  case http(HTTPStatusCode, message: String? = nil)
  /// The body was sent, or may have been, and no answer arrived.
  case unknownOutcome(message: String? = nil)
  /// The upload could not be prepared from the stored files.
  case preparation(message: String? = nil)
  /// The server's task failed.
  case processing(message: String? = nil)
  /// The server's task rejected the file as a duplicate of document `of`.
  case duplicate(of: UInt, message: String? = nil)

  var kind: PendingImportRecord.ErrorKind {
    switch self {
    case .connectivity: .connectivity
    case .unauthorized: .unauthorized
    case .http: .http
    case .unknownOutcome: .unknownOutcome
    case .preparation: .preparation
    case .processing: .processing
    case .duplicate: .duplicate
    }
  }

  var message: String? {
    switch self {
    case .connectivity(let message), .unauthorized(let message), .http(_, let message),
      .unknownOutcome(let message), .preparation(let message), .processing(let message),
      .duplicate(_, let message):
      message
    }
  }

  var status: HTTPStatusCode? {
    switch self {
    case .unauthorized: .unauthorized
    case .http(let status, _): status
    case .connectivity, .unknownOutcome, .preparation, .processing, .duplicate: nil
    }
  }

  var duplicateOf: UInt? {
    if case .duplicate(let documentID, _) = self { documentID } else { nil }
  }
}

/// A step in a pending import's life. The path without a failure is
/// `draft → queued → uploading → accepted → consumed`;
/// ``ImportStateMachine/sources(of:)`` lists where each step may start.
public enum ImportTransition: Sendable, Equatable {
  /// The user saved the draft.
  case enqueue
  /// A process takes it to send it under `filename`. If the outcome of the
  /// last attempt was unknown, the server was asked and has nothing of it.
  case beginUpload(filename: String)
  /// The server took the upload. `taskUUID` is `nil` for a server that does
  /// not name the task.
  case accept(taskUUID: UUID?)
  /// The attempt is made again without the user: the server was not reached,
  /// it wants a sign-in first, or the upload was interrupted.
  case postpone(ImportFailure)
  /// The attempt failed and waits for the user. From `queued` when the outcome
  /// of the last one cannot be told.
  case fail(ImportFailure)
  /// The server created the document. From `queued` when a check finds the
  /// document of an upload whose answer was lost.
  case consume(documentID: UInt, duplicateOf: UInt?)
  /// The server's task ended without a document.
  case reject(ImportFailure)
  /// The user asked to send it again.
  case retry
  /// The user takes it back to edit it.
  case edit

  var name: String {
    switch self {
    case .enqueue: "enqueue"
    case .beginUpload: "beginUpload"
    case .accept: "accept"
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
  /// The draft was moved to another server than the one it was edited for.
  case movedToOtherServer
  /// The import was sent again since the attempt the transition is about.
  case otherAttempt
}

extension ImportTransitionError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .movedToOtherServer: String(localized: .imports(.draftMoved))
    case .illegal, .notADraft, .otherAttempt: nil
    }
  }
}

public enum ImportStateMachine {
  /// The states `transition` may start from.
  public static func sources(of transition: ImportTransition) -> Set<PendingImportRecord.State> {
    switch transition {
    case .enqueue: [.draft]
    case .beginUpload: [.queued]
    case .accept, .postpone: [.uploading]
    case .fail: [.queued, .uploading]
    case .consume: [.queued, .accepted]
    case .reject: [.accepted]
    case .retry: [.failed, .rejected]
    case .edit: [.queued, .failed, .rejected]
    }
  }

  /// Applies `transition` to `record`, or throws
  /// ``ImportTransitionError/illegal(transition:from:)`` and leaves it as it is.
  ///
  /// The last error stays on the row through `retry`, `edit` and `enqueue`:
  /// after an unknown outcome the server is asked whether that attempt arrived
  /// before `beginUpload` clears it.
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
      record.uploadStartedAt = now
      record.uploadFilename = filename
      record.uploadReduced = record.metadata.reducesImages
      set(nil, on: &record)
    case .accept(let taskUUID):
      record.state = .accepted
      record.acceptedAt = now
      record.heartbeatAt = nil
      record.taskUuid = taskUUID
      set(nil, on: &record)
    case .postpone(let failure):
      // `queuedAt` stays, so it keeps its place.
      record.state = .queued
      record.heartbeatAt = nil
      set(failure, on: &record)
    case .fail(let failure):
      record.state = .failed
      record.heartbeatAt = nil
      // A failure to ask about the last attempt does not settle its outcome.
      let isUnknown = record.errorKind == .unknownOutcome
      set(isUnknown ? .unknownOutcome(message: failure.message) : failure, on: &record)
    case .consume(let documentID, let duplicateOf):
      record.state = .consumed
      record.heartbeatAt = nil
      record.documentId = documentID
      record.duplicateOf = duplicateOf
      record.finishedAt = now
      record.seenAt = nil
      set(nil, on: &record)
    case .reject(let failure):
      record.state = .rejected
      record.duplicateOf = failure.duplicateOf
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

  private static func set(_ failure: ImportFailure?, on record: inout PendingImportRecord) {
    record.errorKind = failure?.kind
    record.errorMessage = failure?.message
    record.errorStatus = failure?.status?.rawValue
  }
}
