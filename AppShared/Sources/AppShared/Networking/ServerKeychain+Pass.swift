//
//  ServerKeychain+Pass.swift
//  AppShared
//
//  The keychain pass: finishing a switch between synced and local items,
//  moving extra headers out of the database, and finding servers synced from
//  the user's other devices.
//

import Common
import Foundation
import Persistence
import os

/// A server whose login on this device differs from the one in iCloud
/// Keychain. Neither is overwritten until the user picks one.
public struct KeychainConflict: Identifiable, Equatable, Sendable {
  public var url: URL
  public var username: String

  public var id: KeychainItemKey { ServerKeychain.key(url: url, username: username) }
}

/// What a pass found, for ``ConnectionManager`` to apply.
struct KeychainPassOutcome: Sendable {
  /// Each row's payload; `nil` for none, a raw legacy token, or a failed read.
  var payloads: [UUID: ServerKeychainPayload?] = [:]
  /// Rows whose item is definitely not there (`errSecItemNotFound`).
  var missing: Set<UUID> = []
  /// Rows inserted for servers found in the synced keychain.
  var added: [UUID] = []
  var conflicts: [KeychainConflict] = []
  var transitionComplete = false
}

extension ServerKeychain {
  // MARK: Switching modes

  /// Puts each server's item in `target`'s class, item by item; nothing is
  /// rewritten in bulk.
  ///
  /// To **synced**: a synced item is used as it is. A local one (or a legacy
  /// raw token) is published only if no synced one exists; if both exist and
  /// differ, that is a ``KeychainConflict`` for the user, and neither is
  /// written.
  ///
  /// To **local**: a synced item is copied to a local one, which is read back.
  /// Synced items are never updated or deleted.
  ///
  /// On the first switch (from builds without the payload), a server with no
  /// item that signs in without credentials gets a payload without a token.
  ///
  /// The switch is recorded as finished only when every server succeeded and
  /// no conflict is left; otherwise the next pass resumes it.
  func transition(to target: ServerKeychainMode, records: [ConnectionRecord])
    -> (complete: Bool, conflicts: [KeychainConflict])
  {
    let from = appliedMode
    guard from != target else { return (true, []) }

    var complete = true
    var conflicts: [KeychainConflict] = []
    let byKey = Dictionary(grouping: records, by: Self.key(for:))
    for key in byKey.keys.sorted(by: { $0.description < $1.description }) {
      let record = byKey[key]![0]
      let url = record.url
      let username = record.user.username
      let credentialless = record.authMethod == nil || record.authMethod == "none"
      do {
        switch target {
        case .synced:
          let local = try readLocal(url: url, username: username)
          if let synced = try read(key, synchronizable: true) {
            if let local, local.differs(from: synced) {
              conflicts.append(KeychainConflict(url: url, username: username))
              complete = false
            }
          } else if let local {
            try publish(local.upgraded(authMethod: record.authMethod), key: key)
          } else if from == nil, credentialless {
            try publish(ServerKeychainPayload(token: nil, authMethod: record.authMethod), key: key)
          }

        case .local:
          if from == .synced, let synced = try read(key, synchronizable: true) {
            try writeVerified(
              synced.upgraded(authMethod: record.authMethod), key: key, synchronizable: false)
          } else if let local = try readLocal(url: url, username: username) {
            // A legacy raw token, or one filed under the exact old URL string.
            let atKey = try read(key, synchronizable: false)
            if local.payload == nil || atKey == nil {
              try writeVerified(
                local.upgraded(authMethod: record.authMethod), key: key, synchronizable: false)
            }
          } else if from == nil, credentialless {
            try writeVerified(
              ServerKeychainPayload(token: nil, authMethod: record.authMethod), key: key,
              synchronizable: false)
          }
        }
      } catch {
        Logger.api.error(
          "Keychain switch to \(target.rawValue, privacy: .public) failed for a server: \(error)")
        complete = false
      }
    }

    if complete {
      setAppliedMode(target)
      Logger.api.notice("Server keychain items are now \(target.rawValue, privacy: .public)")
    }
    return (complete, conflicts)
  }

  /// Adds a synced item; never replaces one that appeared meanwhile.
  private func publish(_ payload: ServerKeychainPayload, key: KeychainItemKey)
    throws(Keychain.KeychainError)
  {
    try store.add(payload.encoded(), for: key, synchronizable: true)
    guard try read(key, synchronizable: true)?.payload == payload else {
      throw .invalidItemFormat
    }
  }

  /// Applies the user's choice for a conflict: the iCloud login replaces this
  /// device's local one, or this device's replaces the iCloud one.
  func resolve(_ conflict: KeychainConflict, useICloud: Bool, authMethod: String?)
    throws(Keychain.KeychainError)
  {
    let key = conflict.id
    guard let synced = try read(key, synchronizable: true),
      let local = try readLocal(url: conflict.url, username: conflict.username)
    else { throw .itemNotFound }
    if useICloud {
      try writeVerified(
        synced.upgraded(authMethod: authMethod), key: key, synchronizable: false)
    } else {
      let payload = local.upgraded(authMethod: authMethod)
      try writeVerified(payload, key: key, synchronizable: true)
      try writeVerified(payload, key: key, synchronizable: false)
    }
  }

  // MARK: The pass

  /// One pass over the server table and the keychain.
  ///
  /// With `writes`: resumes an unfinished mode switch, writes pending header
  /// edits and moves pre-keychain headers into the keychain, clearing each
  /// database copy only once the keychain copy reads back equal (and only if
  /// the column still holds that value). Then, always: reads each server's
  /// item, and with sync on and `discover`, adds a row for each synced item
  /// this device has neither a row for nor a dismissal of.
  ///
  /// Blocking. The app runs it off the main actor, except for the read-only
  /// launch pass whose result the first frame needs.
  static func runPass(
    keychain: ServerKeychain, database: Database, writes: Bool, discover: Bool
  ) -> KeychainPassOutcome {
    var outcome = KeychainPassOutcome()
    let records: [ConnectionRecord]
    do {
      records = try database.allConnections()
    } catch {
      Logger.api.error("Keychain pass could not read the servers: \(error)")
      return outcome
    }

    if writes {
      let (complete, conflicts) = keychain.transition(to: keychain.mode, records: records)
      outcome.conflicts = conflicts
      outcome.transitionComplete = complete
      keychain.flushHeaders(records: records, database: database)
    } else {
      outcome.transitionComplete = keychain.isTransitionComplete
    }

    for record in records {
      do {
        let value = try keychain.value(url: record.url, username: record.user.username)
        outcome.payloads[record.id] = .some(value?.payload)
        if value == nil {
          outcome.missing.insert(record.id)
        }
      } catch {
        Logger.api.notice("Could not read a server's keychain item: \(error)")
        outcome.payloads[record.id] = .some(nil)
      }
    }

    if discover, keychain.mode == .synced {
      keychain.discover(records: records, database: database, into: &outcome)
    }
    return outcome
  }

  /// Pending edits first, then headers from before the keychain held them.
  /// Rows go in a stable order, so of two legacy rows for one server with
  /// different headers, the same one wins every time and the other is left
  /// as it is.
  private func flushHeaders(records: [ConnectionRecord], database: Database) {
    for record in records.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
      let key = Self.key(for: record)
      do {
        if let pending = record.pendingExtraHeaders {
          _ = try writeHeaders(ServerKeychainPayload.headers(pending), key: key)
          try database.clearPendingExtraHeaders(forConnection: record.id, ifEqualTo: pending)
          continue
        }
        let legacy = record.extraHeaders
        guard !legacy.isEmpty,
          let current = try read(key, synchronizable: mode.synchronizable)?.payload
        else { continue }
        let headers = ServerKeychainPayload.headers(legacy)
        if current.extraHeaders.isEmpty {
          _ = try writeHeaders(headers, key: key)
        } else if current.extraHeaders != headers {
          Logger.api.warning(
            "A server's stored extra headers differ from its keychain item's; leaving them in place"
          )
          continue
        }
        try database.clearExtraHeaders(forConnection: record.id, ifEqualTo: legacy)
      } catch {
        Logger.api.error("Moving a server's extra headers to the keychain failed: \(error)")
      }
    }
  }

  private func discover(
    records: [ConnectionRecord], database: Database, into outcome: inout KeychainPassOutcome
  ) {
    let keys: [KeychainItemKey]
    do {
      keys = try store.keys(synchronizable: true)
    } catch {
      Logger.api.notice("Could not list synced servers: \(error)")
      return
    }
    let known = Set(records.map(Self.key(for:)))
    for key in keys where !known.contains(key) {
      do {
        // Gone since the listing: the snapshot changed, so the next pass decides.
        guard let payload = try read(key, synchronizable: true)?.payload,
          let url = URL(string: key.service)
        else { continue }
        let id = UUID()
        let record = ConnectionRecord(
          id: id, url: url,
          user: .init(id: 0, isSuperUser: false, username: key.account),
          authMethod: payload.authMethod)
        if try database.insertDiscoveredConnection(record) {
          outcome.added.append(id)
          outcome.payloads[id] = .some(payload)
          Logger.api.notice("Added a server from iCloud Keychain")
        }
      } catch {
        Logger.api.error("Could not add a server from iCloud Keychain: \(error)")
      }
    }
  }
}
