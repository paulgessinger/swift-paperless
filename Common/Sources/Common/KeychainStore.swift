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

/// Generic-password storage, one item class at a time.
///
/// `synchronizable` is part of an item's primary key, so a key can hold a
/// local item and an iCloud Keychain item side by side. Every call names the
/// class it acts on; nothing here matches both, so a local operation can never
/// reach the copy on the user's other devices.
public protocol KeychainStore: Sendable {
  /// The value of the item under `key` in the given class, or `nil` when there
  /// is none (`errSecItemNotFound`). Any other failure throws.
  func read(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError) -> Data?

  /// The keys of every item in the given class, read from attributes only.
  func keys(synchronizable: Bool) throws(Keychain.KeychainError) -> [KeychainItemKey]

  /// Adds an item. Throws `.duplicateItem` if the key exists in that class.
  func add(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)

  /// Replaces an item's value. Throws `.itemNotFound` if there is none.
  func update(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)

  /// Deletes an item. Throws `.itemNotFound` if there is none.
  func delete(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError)
}

extension KeychainStore {
  /// Adds the item, or replaces its value if it exists.
  public func set(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    do {
      try update(data, for: key, synchronizable: synchronizable)
    } catch .itemNotFound {
      try add(data, for: key, synchronizable: synchronizable)
    }
  }
}

/// ``KeychainStore`` over the Security framework, in the app's default
/// keychain access group, which the Share Extension shares.
public struct SystemKeychainStore: KeychainStore {
  public init() {}

  private func query(_ key: KeychainItemKey, synchronizable: Bool) -> [String: Any] {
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

  public func read(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError)
    -> Data?
  {
    // `kSecReturnData` is only valid with `kSecMatchLimitOne`.
    var query = query(key, synchronizable: synchronizable)
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    query[kSecReturnData as String] = true

    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw .unexpectedStatus(status) }
    guard let data = result as? Data else { throw .invalidItemFormat }
    return data
  }

  public func keys(synchronizable: Bool) throws(Keychain.KeychainError) -> [KeychainItemKey] {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrSynchronizable as String: synchronizable,
      kSecUseDataProtectionKeychain as String: true,
      kSecMatchLimit as String: kSecMatchLimitAll,
      kSecReturnAttributes as String: true,
    ]

    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess else { throw .unexpectedStatus(status) }
    guard let rows = result as? [[String: Any]] else { throw .invalidItemFormat }
    return rows.compactMap { attributes in
      guard let service = attributes[kSecAttrService as String] as? String,
        let account = attributes[kSecAttrAccount as String] as? String
      else { return nil }
      return KeychainItemKey(service: service, account: account)
    }
  }

  public func add(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    var attributes = query(key, synchronizable: synchronizable)
    attributes.merge(Keychain.updateAttributes(value: data)) { _, new in new }
    let status = SecItemAdd(attributes as CFDictionary, nil)
    if status == errSecDuplicateItem { throw .duplicateItem }
    guard status == errSecSuccess else { throw .unexpectedStatus(status) }
  }

  public func update(_ data: Data, for key: KeychainItemKey, synchronizable: Bool)
    throws(Keychain.KeychainError)
  {
    let status = SecItemUpdate(
      query(key, synchronizable: synchronizable) as CFDictionary,
      Keychain.updateAttributes(value: data) as CFDictionary)
    if status == errSecItemNotFound { throw .itemNotFound }
    guard status == errSecSuccess else { throw .unexpectedStatus(status) }
  }

  public func delete(_ key: KeychainItemKey, synchronizable: Bool) throws(Keychain.KeychainError) {
    let status = SecItemDelete(query(key, synchronizable: synchronizable) as CFDictionary)
    if status == errSecItemNotFound { throw .itemNotFound }
    guard status == errSecSuccess else { throw .unexpectedStatus(status) }
  }
}
