import CommonTestSupport
import Foundation
import Testing

@testable import AppShared

@MainActor
@Suite
struct FieldSelectionStoreTests {
  @Test("A selection set on the store reaches its projection, and the last one wins")
  func writesThrough() async throws {
    let harness = try await StoreHarness.make()
    #expect(harness.store.fieldSelection(for: .detail) == nil)

    harness.store.setFieldSelection(["a"], for: .detail)
    harness.store.setFieldSelection(["a", "b"], for: .detail)
    harness.store.setFieldSelection(["b"], for: .detail)
    await harness.store.fieldSelectionSave?.value
    try await waitUntil { harness.store.fieldSelection(for: .detail) == ["b"] }

    harness.store.setFieldSelection(nil, for: .detail)
    try await waitUntil { harness.store.fieldSelection(for: .detail) == nil }
  }
}
