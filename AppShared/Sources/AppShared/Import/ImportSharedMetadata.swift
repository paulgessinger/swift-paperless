import DataModel
import Foundation
import Persistence

/// The fields several drafts share, for editing them together.
extension PendingImportMetadata {
  /// What all of `drafts` have in common: a field in which they differ is
  /// empty, and of the tags and custom fields only those on every draft are
  /// listed. The title is always empty.
  public static func common(to drafts: [PendingImportMetadata]) -> PendingImportMetadata {
    guard let first = drafts.first else { return PendingImportMetadata() }
    func same<T: Equatable>(_ field: KeyPath<PendingImportMetadata, T?>) -> T? {
      drafts.allSatisfy { $0[keyPath: field] == first[keyPath: field] }
        ? first[keyPath: field] : nil
    }
    return PendingImportMetadata(
      asn: same(\.asn), created: same(\.created), correspondent: same(\.correspondent),
      documentType: same(\.documentType), storagePath: same(\.storagePath),
      tags: first.tags.filter { tag in
        drafts.allSatisfy { $0.tags.contains { $0.id == tag.id } }
      },
      customFields: first.customFields.filter { field in
        drafts.allSatisfy { $0.customFields.contains(field) }
      },
      useOriginalFilename: drafts.allSatisfy(\.useOriginalFilename),
      reducesImages: drafts.allSatisfy(\.reducesImages))
  }

  /// A field that several drafts can share.
  public enum SharedField: Hashable, Sendable {
    case asn, created, correspondent, documentType, storagePath, tags
    case customField(UInt)
  }

  /// The shared fields in which `drafts` do not all have the same value. A
  /// custom field that only some drafts have counts as differing.
  public static func differing(in drafts: [PendingImportMetadata]) -> Set<SharedField> {
    guard let first = drafts.first else { return [] }
    var result: Set<SharedField> = []
    func check<T: Equatable>(_ field: SharedField, _ value: (PendingImportMetadata) -> T) {
      if !drafts.allSatisfy({ value($0) == value(first) }) { result.insert(field) }
    }
    check(.asn, \.asn)
    check(.created, \.created)
    check(.correspondent, \.correspondent?.id)
    check(.documentType, \.documentType?.id)
    check(.storagePath, \.storagePath?.id)
    check(.tags) { Set($0.tags.map(\.id)) }
    for id in Set(drafts.flatMap { $0.customFields.map(\.field.id) }) {
      check(.customField(id)) { draft in draft.customFields.first { $0.field.id == id }?.value }
    }
    return result
  }

  /// Makes the changes that lead from `old` to `new` and leaves everything
  /// else, so a draft keeps what was set on it alone. Tags and custom fields
  /// are added and removed one by one. The title, the filename option and the
  /// size of the images are each draft's own.
  public mutating func apply(
    changesFrom old: PendingImportMetadata, to new: PendingImportMetadata
  ) {
    func update<T: Equatable>(_ field: WritableKeyPath<PendingImportMetadata, T?>) {
      if old[keyPath: field] != new[keyPath: field] {
        self[keyPath: field] = new[keyPath: field]
      }
    }
    update(\.asn)
    update(\.created)
    update(\.correspondent)
    update(\.documentType)
    update(\.storagePath)

    let keptTags = Set(new.tags.map(\.id))
    let removedTags = Set(old.tags.map(\.id)).subtracting(keptTags)
    tags.removeAll { removedTags.contains($0.id) }
    for tag in new.tags
    where !old.tags.contains(where: { $0.id == tag.id })
      && !tags.contains(where: { $0.id == tag.id })
    {
      tags.append(tag)
    }

    let keptFields = Set(new.customFields.map(\.field.id))
    let removedFields = Set(old.customFields.map(\.field.id)).subtracting(keptFields)
    customFields.removeAll { removedFields.contains($0.field.id) }
    for value in new.customFields where !old.customFields.contains(value) {
      if let index = customFields.firstIndex(where: { $0.field.id == value.field.id }) {
        customFields[index] = value
      } else {
        customFields.append(value)
      }
    }
  }
}
