//
//  InMemoryKeychainStore.swift
//  Common
//

import Foundation
import os

/// ``KeychainStore`` in memory, for host tests and previews: real
/// synchronizable keychain calls need an entitled app.
///
/// Models the keychain's behaviour: the sync flag is part of the primary key,
/// so a local and a synchronizable item coexist under one key; adding an
/// existing item fails with `.duplicateItem`; updating or deleting a missing
/// one fails with `.itemNotFound`.
public final class InMemoryKeychainStore: KeychainStore {
  private struct Slot: Hashable {
    var key: KeychainItemKey
    var synchronizable: Bool
  }

  private struct State {
    var items: [Slot: Data] = [:]
    var failure: Keychain.KeychainError?
    /// Listed, but gone by the time a read asks for the value.
    var vanishing: Set<Slot> = []
    var writes = 0
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  public init() {}

  /// Makes every following call throw `error`, or succeed again for `nil`, as
  /// a locked device does.
  public func setFailure(_ error: Keychain.KeychainError?) {
    state.withLock { $0.failure = error }
  }

  /// Keeps the item listed by ``keys(synchronizable:)`` while reads find
  /// nothing: an item deleted between enumeration and the read.
  public func vanishOnRead(_ key: KeychainItemKey, synchronizable: Bool) {
    state.withLock { _ = $0.vanishing.insert(Slot(key: key, synchronizable: synchronizable)) }
  }

  /// How many adds, updates and deletes succeeded.
  public var writeCount: Int { state.withLock { $0.writes } }

  /// The raw value under `key` in the given class, bypassing any failure.
  public func data(for key: KeychainItemKey, synchronizable: Bool) -> Data? {
    state.withLock { $0.items[Slot(key: key, synchronizable: synchronizable)] }
  }

  private func withState<T>(_ body: (inout State) throws(Keychain.KeychainError) -> T)
    throws(Keychain.KeychainError) -> T
  {
    let result: Result<T, Keychain.KeychainError> = state.withLockUnchecked { state in
      if let failure = state.failure { return .failure(failure) }
      do throws(Keychain.KeychainError) {
        return .success(try body(&state))
      } catch {
        return .failure(error)
      }
    }
    return try result.get()
  }

  public func read(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError)
    -> Data?
  {
    let slot = Slot(key: key, synchronizable: synchronizable)
    return try withState { state in
      state.vanishing.contains(slot) ? nil : state.items[slot]
    }
  }

  public func keys(synchronizable: Bool) throws(Keychain.KeychainError) -> [KeychainItemKey] {
    try withState { state in
      state.items.keys.filter { $0.synchronizable == synchronizable }.map(\.key)
    }
  }

  public func add(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    let slot = Slot(key: key, synchronizable: synchronizable)
    try withState { state throws(Keychain.KeychainError) in
      guard state.items[slot] == nil else { throw .duplicateItem }
      state.items[slot] = data
      state.writes += 1
    }
  }

  public func update(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    let slot = Slot(key: key, synchronizable: synchronizable)
    try withState { state throws(Keychain.KeychainError) in
      guard state.items[slot] != nil else { throw .itemNotFound }
      state.items[slot] = data
      state.writes += 1
    }
  }

  public func delete(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError) {
    let slot = Slot(key: key, synchronizable: synchronizable)
    try withState { state throws(Keychain.KeychainError) in
      guard state.items.removeValue(forKey: slot) != nil else { throw .itemNotFound }
      state.vanishing.remove(slot)
      state.writes += 1
    }
  }
}
