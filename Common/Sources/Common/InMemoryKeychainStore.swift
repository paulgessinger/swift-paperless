//
//  InMemoryKeychainStore.swift
//  Common
//

import Foundation
import os

/// ``KeychainStore`` in memory, for host tests and previews: real
/// synchronizable keychain calls need an entitled app.
///
/// Items are keyed by key *and* sync flag, like the real keychain, so a test
/// can hold a synced and a local copy of one server side by side.
public final class InMemoryKeychainStore: KeychainStore {
  private struct Slot: Hashable {
    var key: KeychainItemKey
    var synchronizable: Bool
  }

  private let state = OSAllocatedUnfairLock<[Slot: Data]>(initialState: [:])
  /// When set, every call throws it, as a locked device does.
  private let failure = OSAllocatedUnfairLock<Keychain.KeychainError?>(initialState: nil)

  public init() {}

  /// Makes every following call throw `error`, or succeed again for `nil`.
  public func setFailure(_ error: Keychain.KeychainError?) {
    failure.withLock { $0 = error }
  }

  private func checkFailure() throws(Keychain.KeychainError) {
    if let error = failure.withLock({ $0 }) { throw error }
  }

  public func items(for key: KeychainItemKey) throws(Keychain.KeychainError) -> [KeychainItem] {
    try checkFailure()
    return state.withLock { items in
      [true, false].compactMap { synchronizable in
        items[Slot(key: key, synchronizable: synchronizable)].map {
          KeychainItem(key: key, synchronizable: synchronizable, data: $0)
        }
      }
    }
  }

  public func allItems() throws(Keychain.KeychainError) -> [KeychainItem] {
    try checkFailure()
    return state.withLock { items in
      items.keys.map { KeychainItem(key: $0.key, synchronizable: $0.synchronizable) }
    }
  }

  public func set(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    try checkFailure()
    state.withLock { $0[Slot(key: key, synchronizable: synchronizable)] = data }
  }

  public func delete(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError) {
    try checkFailure()
    _ = state.withLock { $0.removeValue(forKey: Slot(key: key, synchronizable: synchronizable)) }
  }

  /// The raw value under `key` with the given flag, bypassing any failure.
  public func data(for key: KeychainItemKey, synchronizable: Bool) -> Data? {
    state.withLock { $0[Slot(key: key, synchronizable: synchronizable)] }
  }
}
