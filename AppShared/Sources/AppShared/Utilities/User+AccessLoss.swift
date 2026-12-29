//
//  User+AccessLoss.swift
//  AppShared
//

import DataModel
import Foundation

extension User {
  /// A warning for the access to an object that this user has with its `saved`
  /// permissions but not with the `edited` ones, or `nil` if they keep it.
  public func accessLossWarning<Object: PermissionsModel>(from saved: Object, to edited: Object)
    -> LocalizedStringResource?
  {
    let losesView = canView(saved) && !canView(edited)
    let losesChange = canChange(saved) && !canChange(edited)
    return switch (losesView, losesChange) {
    case (true, true): .permissions(.canNoLongerViewOrChange)
    case (false, true): .permissions(.canNoLongerChange)
    case (true, false): .permissions(.canNoLongerView)
    case (false, false): nil
    }
  }
}
