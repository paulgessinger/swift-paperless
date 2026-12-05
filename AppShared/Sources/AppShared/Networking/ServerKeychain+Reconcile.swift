//
//  ServerKeychain+Reconcile.swift
//  AppShared
//

import Common
import Foundation
import Persistence
import os

/// The outcome of ``ServerKeychain/reconcile(records:pruneMissing:)``.
public struct ServerKeychainReconciliation: Equatable, Sendable {
  /// Each local server's payload after the pass, as read back from the
  /// keychain. A server whose item couldn't be written or verified is absent.
  public var payloads: [UUID: ServerKeychainPayload] = [:]
  /// Synchronizable payloads no local row has the key of.
  public var discovered: [ServerKeychainPayload] = []
  /// Rows whose items are gone, synced and local: the server was removed on
  /// another device.
  public var removed: [UUID] = []

  /// Whether every local server left the pass with a verified payload.
  public func isComplete(for records: [ConnectionRecord]) -> Bool {
    records.allSatisfy { payloads[$0.id] != nil || removed.contains($0.id) }
  }
}

extension ServerKeychain {
  /// Brings the keychain in line with the local rows and the sync setting.
  ///
  /// Per server key, with sync **on**:
  /// - synced item present: it wins; a local copy is deleted.
  /// - only a local item (a token from before sync, or written while sync was
  ///   off): it is converted to a payload, written synced, verified, and the
  ///   local one deleted.
  /// - neither: removed on another device if `pruneMissing`, else (a server
  ///   that never had a token) a payload is created from the row.
  ///
  /// With sync **off**: the local item is kept (converted to a payload if
  /// legacy); a server with only a synced item gets a local copy, and the
  /// synced item is left alone so the user's other devices keep it.
  ///
  /// Idempotent. Its steady-state cost is one attribute query plus one read
  /// per server; writes happen only when an item's state has to change. A
  /// failure on one server is logged and leaves that server out of
  /// ``ServerKeychainReconciliation/payloads``; only a failed listing throws.
  public func reconcile(records: [ConnectionRecord], pruneMissing: Bool)
    throws(Keychain.KeychainError) -> ServerKeychainReconciliation
  {
    let syncOn = isSyncEnabled
    let items = try store.allItems()
    let synced = Set(items.filter(\.synchronizable).map(\.key))
    let local = Set(items.filter { !$0.synchronizable }.map(\.key))

    var result = ServerKeychainReconciliation()
    let byKey = Dictionary(grouping: records, by: Self.key(for:))

    for (key, rows) in byKey {
      let record = rows[0]
      do {
        let payload = try reconcile(
          key: key, record: record, hasSynced: synced.contains(key),
          hasLocal: local.contains(key), syncOn: syncOn, pruneMissing: pruneMissing)
        for row in rows {
          if let payload {
            result.payloads[row.id] = payload
          } else {
            result.removed.append(row.id)
          }
        }
      } catch {
        Logger.api.error("Keychain reconcile failed for a server: \(error)")
      }
    }

    if syncOn {
      for key in synced.subtracting(byKey.keys) {
        do {
          guard
            let payload = try store.items(for: key).first(where: \.synchronizable)?.data
              .map(ServerKeychainValue.init(data:))?.payload,
            payload.key == key
          else { continue }
          result.discovered.append(payload)
        } catch {
          Logger.api.error("Could not read a synced server item: \(error)")
        }
      }
      result.discovered.sort { $0.key.description < $1.key.description }
    }
    return result
  }

  /// One key's step; `nil` means the server was removed elsewhere.
  ///
  /// Headers still in the row's column are newer than the item's: the column
  /// only holds headers from before the keychain held them, or an edit the
  /// keychain refused. They are written into the payload, which is read back
  /// before the caller empties the column.
  private func reconcile(
    key: KeychainItemKey, record: ConnectionRecord, hasSynced: Bool, hasLocal: Bool,
    syncOn: Bool, pruneMissing: Bool
  ) throws(Keychain.KeychainError) -> ServerKeychainPayload? {
    guard
      var payload = try basePayload(
        key: key, record: record, hasSynced: hasSynced, hasLocal: hasLocal, syncOn: syncOn,
        pruneMissing: pruneMissing)
    else { return nil }
    let columnHeaders = record.extraHeaders.map {
      ServerKeychainPayload.Header(id: $0.id, key: $0.key, value: $0.value)
    }
    if !columnHeaders.isEmpty, payload.extraHeaders != columnHeaders {
      payload.extraHeaders = columnHeaders
      payload = try writeVerified(payload, synchronizable: syncOn)
    }
    return payload
  }

  private func basePayload(
    key: KeychainItemKey, record: ConnectionRecord, hasSynced: Bool, hasLocal: Bool,
    syncOn: Bool, pruneMissing: Bool
  ) throws(Keychain.KeychainError) -> ServerKeychainPayload? {
    func read(synchronizable: Bool) throws(Keychain.KeychainError) -> ServerKeychainValue? {
      try store.items(for: key).first { $0.synchronizable == synchronizable }?.data
        .map(ServerKeychainValue.init(data:))
    }
    func payload(from value: ServerKeychainValue?) -> ServerKeychainPayload {
      value?.payload ?? ServerKeychainPayload(record: record, token: value?.token)
    }

    switch (syncOn, hasSynced, hasLocal) {
    case (true, true, _):
      let value = try read(synchronizable: true)
      if let existing = value?.payload {
        if hasLocal { try store.delete(key, synchronizable: false) }
        return existing
      }
      // A synced raw token can only come from a build that never wrote one;
      // convert it in place like a local one.
      return try writeVerified(payload(from: value), synchronizable: true)

    case (true, false, true):
      let value = try read(synchronizable: false)
      return try writeVerified(payload(from: value), synchronizable: true)

    case (false, _, true):
      let value = try read(synchronizable: false)
      if let existing = value?.payload { return existing }
      return try writeVerified(payload(from: value), synchronizable: false)

    case (false, true, false):
      let value = try read(synchronizable: true)
      return try writeVerified(payload(from: value), synchronizable: false)

    case (_, false, false):
      if pruneMissing { return nil }
      return try writeVerified(payload(from: nil), synchronizable: syncOn)
    }
  }

  /// Writes `payload` and reads it back; throws unless the read matches.
  private func writeVerified(_ payload: ServerKeychainPayload, synchronizable: Bool)
    throws(Keychain.KeychainError) -> ServerKeychainPayload
  {
    try store.set(payload.encoded(), for: payload.key, synchronizable: synchronizable)
    let readBack = try store.items(for: payload.key)
      .first { $0.synchronizable == synchronizable }?.data
      .map(ServerKeychainValue.init(data:))?.payload
    guard readBack == payload else { throw .invalidItemFormat }
    if synchronizable {
      try store.delete(payload.key, synchronizable: false)
    }
    return payload
  }
}
