import Foundation
import Testing

@testable import AppShared

@Suite
struct FieldSelectionDraftTests {
  func draft(_ stored: [String]?) -> FieldSelectionDraft {
    FieldSelectionDraft(stored: stored, defaults: ["a", "b", "c"])
  }

  @Test("Without a stored selection the default is shown, and stays unstored")
  func startsAtDefault() {
    #expect(draft(nil).shown == ["a", "b", "c"])
    #expect(draft(nil).stored == nil)
  }

  @Test("An empty selection is not the default")
  func empty() {
    #expect(draft([]).shown.isEmpty)
    #expect(draft([]).stored == [])
  }

  @Test("Hiding and showing again appends, and only the default order is the default")
  func hideAndShow() {
    var draft = draft(nil)
    draft.hide("b")
    #expect(draft.stored == ["a", "c"])
    draft.show("b")
    draft.show("b")
    #expect(draft.stored == ["a", "c", "b"])
    draft.move(from: [2], to: 1)
    #expect(draft.stored == nil)
  }

  @Test("Hidden keys come in the caller's order, whatever the caller offers")
  func hidden() {
    let draft = draft(["b", "x"])
    #expect(draft.hidden(from: ["a", "b", "c", "d"]) == ["a", "c", "d"])
    #expect(draft.hidden(from: ["b"]) == [])
  }

  @Test("A key that isn't available keeps its place until hidden")
  func unavailable() {
    var draft = draft(["custom_field_9", "a", "later"])
    draft.show("b")
    #expect(draft.stored == ["custom_field_9", "a", "later", "b"])
    draft.hide("custom_field_9")
    #expect(draft.stored == ["a", "later", "b"])
    #expect(draft.hidden(from: ["a", "b", "c"]) == ["c"])
  }

  @Test("Repeated stored keys count once")
  func duplicates() {
    #expect(draft(["b", "a", "b"]).shown == ["b", "a"])
  }

  @Test(
    "Moving follows List.onMove",
    arguments: [
      (IndexSet([0]), 3, ["b", "c", "a"]), (IndexSet([2]), 0, ["c", "a", "b"]),
      (IndexSet([0]), 1, ["a", "b", "c"]), (IndexSet([0, 2]), 2, ["b", "a", "c"]),
    ])
  func move(source: IndexSet, destination: Int, expected: [String]) {
    var draft = draft(nil)
    draft.move(from: source, to: destination)
    #expect(draft.shown == expected)
  }

  @Test("Reset goes back to the default")
  func reset() {
    var draft = draft(["x"])
    draft.reset()
    #expect(draft.stored == nil)
    #expect(draft.shown == ["a", "b", "c"])
  }
}
