//
//  URLSession+data.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 23.04.2024.
//

import Foundation
import os

// This is here because URLSession.shared.data is otherwise not callable from nonisolated without a warning
// https://forums.developer.apple.com/forums/thread/727823
extension URLSession {
  public nonisolated func getData(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await data(for: request, delegate: nil)
  }

  /// - Parameter onTransfer: reports the bytes this request actually put on the
  ///   wire, once the task's metrics land. Header and body, in both directions,
  ///   summed across redirects and retries. These are *transport* counts: a
  ///   gzipped response reports its compressed size, and a response served from
  ///   `URLCache` reports no body bytes at all — which is what a data meter
  ///   wants and what `Data.count` at the call site cannot tell you.
  public nonisolated func getData(
    for request: URLRequest,
    progress: (@Sendable (Double) -> Void)?,
    onTransfer: (@Sendable (_ sent: Int64, _ received: Int64) -> Void)? = nil
  )
    async throws -> (Data, URLResponse)
  {
    final class Delegate: NSObject, URLSessionTaskDelegate {
      let callback: (@Sendable (Double) -> Void)?
      let onTransfer: (@Sendable (Int64, Int64) -> Void)?

      // Observed right in `didCreateTask`, before the transfer starts: attached
      // any later, a fast transfer can finish first and report nothing.
      private let progressObservation = OSAllocatedUnfairLock<NSKeyValueObservation?>(
        uncheckedState: nil)

      init(
        _ callback: (@Sendable (Double) -> Void)? = nil,
        onTransfer: (@Sendable (Int64, Int64) -> Void)? = nil
      ) {
        self.callback = callback
        self.onTransfer = onTransfer
      }

      func urlSession(_: URLSession, didCreateTask task: URLSessionTask) {
        guard let callback else { return }
        let observation = task.progress.observe(\.fractionCompleted) { progress, _ in
          callback(progress.fractionCompleted)
        }
        progressObservation.withLockUnchecked { $0 = observation }
      }

      func urlSession(
        _: URLSession, task _: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
      ) {
        guard let onTransfer else { return }
        let bytes = metrics.transferredBytes
        onTransfer(bytes.sent, bytes.received)
      }
    }

    let delegate = Delegate(progress, onTransfer: onTransfer)

    return try await data(for: request, delegate: delegate)
  }
}

extension URLSession {
  /// Uploads the file as the request's body.
  ///
  /// - Parameter progress: body bytes sent so far and the body's length, as
  ///   the task reports them. Sent means handed to the transport, not
  ///   acknowledged by the server.
  /// - Parameter onTransfer: as in ``getData(for:progress:onTransfer:)``.
  public nonisolated func getUpload(
    for request: URLRequest,
    fromFile file: URL,
    progress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)?,
    onTransfer: (@Sendable (_ sent: Int64, _ received: Int64) -> Void)? = nil
  ) async throws -> (Data, URLResponse) {
    final class Delegate: NSObject, URLSessionTaskDelegate {
      let progress: (@Sendable (Int64, Int64) -> Void)?
      let onTransfer: (@Sendable (Int64, Int64) -> Void)?

      init(
        _ progress: (@Sendable (Int64, Int64) -> Void)?,
        onTransfer: (@Sendable (Int64, Int64) -> Void)?
      ) {
        self.progress = progress
        self.onTransfer = onTransfer
      }

      func urlSession(
        _: URLSession, task _: URLSessionTask, didSendBodyData _: Int64,
        totalBytesSent: Int64, totalBytesExpectedToSend: Int64
      ) {
        progress?(totalBytesSent, totalBytesExpectedToSend)
      }

      func urlSession(
        _: URLSession, task _: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
      ) {
        guard let onTransfer else { return }
        let bytes = metrics.transferredBytes
        onTransfer(bytes.sent, bytes.received)
      }
    }

    return try await upload(
      for: request, fromFile: file, delegate: Delegate(progress, onTransfer: onTransfer))
  }
}

extension URLSessionTaskMetrics {
  /// Bytes this task actually put on the wire: header and body, in both
  /// directions, summed across every transaction (redirects, retries). These
  /// are *transport* counts — a gzipped response reports its compressed size,
  /// and a response served from `URLCache` reports no body bytes at all.
  ///
  /// Shared by every data-meter feeder so they can't drift apart on what a
  /// "byte transferred" means.
  public var transferredBytes: (sent: Int64, received: Int64) {
    var sent: Int64 = 0
    var received: Int64 = 0
    for transaction in transactionMetrics {
      sent += transaction.countOfRequestHeaderBytesSent
      sent += transaction.countOfRequestBodyBytesSent
      received += transaction.countOfResponseHeaderBytesReceived
      received += transaction.countOfResponseBodyBytesReceived
    }
    return (sent, received)
  }
}
