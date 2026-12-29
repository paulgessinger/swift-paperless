//
//  AccessLossTests.swift
//  AppSharedTests
//

import AppShared
import DataModel
import Foundation
import Testing

@Suite("Warning about losing one's own access")
struct AccessLossTests {
  private let user = User(id: 1, isSuperUser: false, username: "user", groups: [7])

  private func document(owner: Owner, _ permissions: Permissions = .init()) -> Document {
    var document = Document(
      id: 1, title: "Document", created: Date(timeIntervalSince1970: 0), tags: [], owner: owner)
    document.permissions = permissions
    return document
  }

  @Test("Handing the document to someone else warns about what is lost")
  func newOwner() {
    let saved = document(owner: .user(1))

    #expect(
      user.accessLossWarning(from: saved, to: document(owner: .user(2)))
        == .permissions(.canNoLongerViewOrChange))
    #expect(
      user.accessLossWarning(
        from: saved, to: document(owner: .user(2), Permissions { $0.view.groups = [7] }))
        == .permissions(.canNoLongerChange))
    #expect(
      user.accessLossWarning(
        from: saved, to: document(owner: .user(2), Permissions { $0.change.users = [1] })) == nil)
  }

  @Test("Nothing to warn about without a loss")
  func noLoss() {
    let own = document(owner: .user(1))
    let foreign = document(owner: .user(2))
    let superUser = User(id: 1, isSuperUser: true, username: "admin", groups: [])

    #expect(user.accessLossWarning(from: own, to: own) == nil)
    #expect(user.accessLossWarning(from: foreign, to: foreign) == nil)
    #expect(superUser.accessLossWarning(from: own, to: foreign) == nil)
  }
}
