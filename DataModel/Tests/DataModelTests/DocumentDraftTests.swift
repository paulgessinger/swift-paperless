import Foundation
import Testing

@testable import DataModel

@Suite struct DocumentDraftTests {
  private static let day = Date(timeIntervalSince1970: 1_700_000_000)

  private func document(
    title: String = "a", tags: [UInt] = [1, 2], fields: [UInt: Int] = [:]
  ) -> Document {
    Document(
      id: 1, title: title, created: Calendar.current.startOfDay(for: Self.day), tags: tags,
      customFields: CustomFieldRawEntryList(
        fields.sorted { $0.key < $1.key }.map { .init(field: $0.key, value: .integer($0.value)) }))
  }

  @Test("Only the attributes that differ count as changes")
  func changes() {
    var draft = DocumentDraft(document())
    #expect(!draft.hasChanges)

    draft.edited.asn = 4
    draft.edited.permissions = Permissions(
      view: .init(users: [1], groups: []), change: .init(users: [], groups: []))
    #expect(draft.changes == [.asn, .permissions])

    draft.discard()
    #expect(!draft.hasChanges)
  }

  @Test("Reordering, a time of day and server-owned fields are not changes")
  func insignificantDifferences() {
    var draft = DocumentDraft(document(fields: [1: 1, 2: 2]))
    draft.edited.tags.reverse()
    draft.edited.customFields.values.reverse()
    draft.edited.created = draft.edited.created.addingTimeInterval(60)
    draft.edited.modified = .now
    #expect(!draft.hasChanges)
  }

  @Test("A newer document from the server keeps the edits on top of it")
  func receiveKeepsEdits() {
    var draft = DocumentDraft(document(tags: [1, 2], fields: [1: 1, 2: 2, 3: 3]))
    draft.edited.title = "mine"
    draft.edited.tags = [2, 9]
    draft.edited.customFields = CustomFieldRawEntryList([
      .init(field: 1, value: .integer(10)), .init(field: 3, value: .integer(3)),
    ])

    var newer = document(title: "theirs", tags: [1, 2, 5], fields: [1: 1, 2: 2, 3: 30])
    newer.correspondent = 7
    draft.receive(newer)

    #expect(draft.saved == newer)
    #expect(draft.edited.title == "mine")
    #expect(draft.edited.correspondent == 7)
    #expect(draft.edited.tags == [2, 5, 9])
    #expect(
      draft.edited.customFields.values == [
        .init(field: 1, value: .integer(10)), .init(field: 3, value: .integer(30)),
      ])
    #expect(draft.changes == [.title, .tags, .customFields])
  }

  @Test("An unedited draft follows the server")
  func receiveWithoutEdits() {
    var draft = DocumentDraft(document())
    draft.receive(document(title: "new", tags: [3]))
    #expect(draft.edited == document(title: "new", tags: [3]))
    #expect(!draft.hasChanges)
  }

  @Test(
    "A save leaves only the edits made while it ran, whether or not the update arrived earlier",
    arguments: [false, true])
  func confirm(announcedFirst: Bool) {
    var draft = DocumentDraft(document(tags: [1, 2]))
    draft.edited.title = "sent "
    draft.edited.tags = [1, 2, 3]
    let sent = draft.edited
    draft.edited.asn = 4

    // The server trims the title and drops tag 1.
    let updated = document(title: "sent", tags: [2, 3])
    if announcedFirst { draft.receive(updated) }
    draft.confirm(sent, as: updated)

    #expect(draft.saved == updated)
    #expect(draft.edited.title == "sent")
    #expect(draft.edited.tags == [2, 3])
    #expect(draft.changes == [.asn])
  }
}
