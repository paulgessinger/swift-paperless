//
//  SettingKeys.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 26.07.26.
//

import Common
import DataModel
import Foundation

// The app's settings, declared once each. The name is the key the value is
// stored under: it is persisted user data, so renaming one orphans what users
// already have stored.
//
// Keys default to `.device`, which is where these values have always been
// written. Moving an existing key to `.shared` (so the ShareExtension can read
// it) needs a migration of the stored value.
extension SettingKey {
  public static var documentDeleteConfirmation: SettingKey<Bool> {
    .init("documentDeleteConfirmation", default: true)
  }

  /// Not a candidate for syncing across devices: the enrolled biometrics
  /// differ per device, so syncing this would arm the lock on a device the
  /// user never configured.
  public static var enableBiometricAppLock: SettingKey<Bool> {
    .init("enableBiometricAppLock", default: false)
  }

  public static var filterBarConfiguration: SettingKey<FilterBarConfiguration> {
    .init("filterBarConfiguration", default: .default)
  }

  /// Whether the user opted in to sharing usage data, or `nil` until they've
  /// been asked. Shared, because the ShareExtension records telemetry too.
  public static var telemetryOptIn: SettingKey<Bool?> {
    .init("telemetryOptIn", default: nil, scope: .shared)
  }

  /// Whether servers' keychain items are synchronizable (iCloud Keychain) or
  /// local. Per device, so turning it off on one leaves the others syncing.
  /// Shared, so the ShareExtension reads the same class of items.
  public static var syncServersWithICloudKeychain: SettingKey<Bool> {
    .init("syncServersWithICloudKeychain", default: true, scope: .shared)
  }

  /// The `ServerKeychainMode` whose switch last finished, or `nil` before the
  /// first. Until it matches the setting, reads fall back to local items.
  public static var serverKeychainAppliedMode: SettingKey<String?> {
    .init("serverKeychainAppliedMode", default: nil, scope: .shared)
  }

  /// The version this install last launched, which drives the release-notes
  /// sheet. Per-install by definition.
  public static var currentAppVersion: SettingKey<AppVersion?> {
    .init("currentAppVersion", default: nil)
  }
}
