//
//  KeychainStore.swift
//  Common
//

import Foundation
import Security

/// The service and account that identify a generic-password item.
public struct KeychainItemKey: Hashable, Sendable, CustomStringConvertible {
  public var service: String
  public var account: String

  public init(service: String, account: String) {
    self.service = service
    self.account = account
  }

  public var description: String { "\(account)@\(service)" }
}

/// One generic-password item: its key, whether it syncs through iCloud
/// Keychain, and (when asked for) its value.
public struct KeychainItem: Equatable, Sendable {
  public var key: KeychainItemKey
  public var synchronizable: Bool
  public var data: Data?

  public init(key: KeychainItemKey, synchronizable: Bool, data: Data? = nil) {
    self.key = key
    self.synchronizable = synchronizable
    self.data = data
  }
}

/// Generic-password storage, with the synchronizable flag explicit on every
/// call.
///
/// One key can hold two items at once, a synchronizable one and a local one:
/// `kSecAttrSynchronizable` is part of an item's identity. Lookups return both
/// so the caller decides which wins; writes and deletes name one, so a local
/// operation can never reach the copy on the user's other devices.
public protocol KeychainStore: Sendable {
  /// Both items under `key`, synchronizable or not, with their data.
  func items(for key: KeychainItemKey) throws(Keychain.KeychainError) -> [KeychainItem]

  /// Every item's key and sync flag, without data.
  func allItems() throws(Keychain.KeychainError) -> [KeychainItem]

  /// Adds or replaces the item under `key` with the given sync flag.
  func set(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)

  /// Deletes the item under `key` with the given sync flag. No item is not an
  /// error.
  func delete(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError)
}

/// ``KeychainStore`` over the Security framework, in the app's default
/// keychain access group, which the Share Extension shares.
public struct SystemKeychainStore: KeychainStore {
  public init() {}

  private func baseQuery(_ key: KeychainItemKey, synchronizable: Any) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: key.service,
      kSecAttrAccount as String: key.account,
      kSecAttrSynchronizable as String: synchronizable,
      // Synchronizable items need the data-protection keychain on macOS; iOS
      // has no other.
      kSecUseDataProtectionKeychain as String: true,
    ]
  }

  private static func item(from attributes: [String: Any]) -> KeychainItem? {
    guard let service = attributes[kSecAttrService as String] as? String,
      let account = attributes[kSecAttrAccount as String] as? String
    else { return nil }
    let synchronizable = (attributes[kSecAttrSynchronizable as String] as? Bool) ?? false
    return KeychainItem(
      key: KeychainItemKey(service: service, account: account),
      synchronizable: synchronizable,
      data: attributes[kSecValueData as String] as? Data)
  }

  public func items(for key: KeychainItemKey) throws(Keychain.KeychainError) -> [KeychainItem] {
    var query = baseQuery(key, synchronizable: kSecAttrSynchronizableAny)
    query[kSecMatchLimit as String] = kSecMatchLimitAll
    query[kSecReturnAttributes as String] = true
    query[kSecReturnData as String] = true

    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess else { throw .unexpectedStatus(status) }
    guard let rows = result as? [[String: Any]] else { throw .invalidItemFormat }
    return rows.compactMap(Self.item(from:))
  }

  public func allItems() throws(Keychain.KeychainError) -> [KeychainItem] {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
      kSecUseDataProtectionKeychain as String: true,
      kSecMatchLimit as String: kSecMatchLimitAll,
      kSecReturnAttributes as String: true,
    ]

    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess else { throw .unexpectedStatus(status) }
    guard let rows = result as? [[String: Any]] else { throw .invalidItemFormat }
    return rows.compactMap(Self.item(from:))
  }

  public func set(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    let query = baseQuery(key, synchronizable: synchronizable)
    let update = Keychain.updateAttributes(value: data)
    let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw .unexpectedStatus(status) }

    var add = query
    add.merge(update) { _, new in new }
    let addStatus = SecItemAdd(add as CFDictionary, nil)
    guard addStatus == errSecSuccess else { throw .unexpectedStatus(addStatus) }
  }

  public func delete(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError) {
    let status = SecItemDelete(baseQuery(key, synchronizable: synchronizable) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw .unexpectedStatus(status)
    }
  }
}
