import AppShared
import DataModel
import Foundation
import Networking
import Testing

/// A store over an in-memory database that knows `fields`.
@MainActor
func customFieldStore(_ fields: [CustomField]) async throws -> DocumentStore {
  let store = DocumentStore.preview(TransientRepository())
  let repository = store.previewRepository(as: TransientRepository.self)
  repository.addUser(User(id: 1, isSuperUser: false, username: "tester"))
  try repository.login(userId: 1)
  for field in fields {
    _ = try await repository.add(customField: field)
  }
  try await store.sync()
  for _ in 0..<100 where store.customFields.count != fields.count {
    try await Task.sleep(for: .milliseconds(20))
  }
  try #require(store.customFields.count == fields.count)
  return store
}
