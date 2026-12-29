//
//  DocumentDraft.swift
//  DataModel
//

import Foundation

/// A part of a document the app can write to the server, unlike ``DocumentField``,
/// which lists what it can display.
public enum WritableDocumentField: CaseIterable, Hashable, Sendable {
  case title
  case asn
  case documentType
  case correspondent
  case created
  case tags
  case storagePath
  case owner
  case permissions
  case customFields
}

extension WritableDocumentField {
  /// Compares and copies the field's value between two documents.
  fileprivate struct Accessor {
    let differs: (Document, Document) -> Bool
    let copy: (inout Document, Document) -> Void

    init<Value: Equatable>(
      _ property: WritableKeyPath<Document, Value>,
      isSame: @escaping (Value, Value) -> Bool = { $0 == $1 }
    ) {
      differs = { !isSame($0[keyPath: property], $1[keyPath: property]) }
      copy = { $0[keyPath: property] = $1[keyPath: property] }
    }
  }

  fileprivate var accessor: Accessor {
    switch self {
    case .title: Accessor(\.title)
    case .asn: Accessor(\.asn)
    case .documentType: Accessor(\.documentType)
    case .correspondent: Accessor(\.correspondent)
    case .created: Accessor(\.created) { Calendar.current.isDate($0, inSameDayAs: $1) }
    case .tags: Accessor(\.tags) { Set($0) == Set($1) }
    case .storagePath: Accessor(\.storagePath)
    case .owner: Accessor(\.owner)
    case .permissions: Accessor(\.permissions)
    case .customFields: Accessor(\.customFields) { Set($0.values) == Set($1.values) }
    }
  }
}

extension Document {
  /// The writable fields whose values differ from `other`. The order of tags
  /// and custom fields and the time of day of `created` don't count, since the
  /// server keeps none of them.
  public func changedFields(from other: Document) -> Set<WritableDocumentField> {
    Set(WritableDocumentField.allCases.filter { $0.accessor.differs(self, other) })
  }

  /// Takes over the values `other` has for `fields`.
  public mutating func copy(_ fields: Set<WritableDocumentField>, from other: Document) {
    for field in fields { field.accessor.copy(&self, other) }
  }
}

/// A document with edits the server doesn't have yet.
public struct DocumentDraft: Equatable, Sendable {
  /// The document as the server last sent it.
  public private(set) var saved: Document
  /// The document with the edits applied.
  public var edited: Document

  public init(_ document: Document) {
    saved = document
    edited = document
  }

  public var changes: Set<WritableDocumentField> {
    edited.changedFields(from: saved)
  }

  public var hasChanges: Bool { !changes.isEmpty }

  /// Takes a newer document from the server and keeps the edits on top of it.
  /// Tags and custom fields merge one by one, so an edit to one of them doesn't
  /// undo what changed on the server to the others.
  public mutating func receive(_ document: Document) {
    let changes = changes
    var merged = document
    merged.copy(changes.subtracting([.tags, .customFields]), from: edited)

    if changes.contains(.tags) {
      let removed = Set(saved.tags).subtracting(edited.tags)
      let added = edited.tags.filter { !saved.tags.contains($0) }
      merged.tags.removeAll { removed.contains($0) }
      merged.tags += added.filter { !merged.tags.contains($0) }
    }

    if changes.contains(.customFields) {
      let differing = Set(saved.customFields.values)
        .symmetricDifference(edited.customFields.values)
      for field in Set(differing.map(\.field)).sorted() {
        merged.customFields.copyEntry(for: field, from: edited.customFields)
      }
    }

    saved = document
    edited = merged
  }

  /// Settles a save: `sent` reached the server, which answered with `updated`.
  /// Edits made since `sent` was taken from the draft stay unsaved.
  public mutating func confirm(_ sent: Document, as updated: Document) {
    saved = sent
    receive(updated)
  }

  public mutating func discard() {
    edited = saved
  }
}
