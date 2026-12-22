//
//  DocumentDraft.swift
//  DataModel
//

import Foundation

/// A document property the app can write to the server.
public enum DocumentAttribute: CaseIterable, Hashable, Sendable {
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

extension Document {
  /// The writable attributes whose values differ from `other`. The order of tags
  /// and custom fields and the time of day of `created` don't count, since the
  /// server keeps none of them.
  public func changedAttributes(from other: Document) -> Set<DocumentAttribute> {
    Set(DocumentAttribute.allCases.filter { differs(from: other, in: $0) })
  }

  private func differs(from other: Document, in attribute: DocumentAttribute) -> Bool {
    switch attribute {
    case .title: title != other.title
    case .asn: asn != other.asn
    case .documentType: documentType != other.documentType
    case .correspondent: correspondent != other.correspondent
    case .created: !Calendar.current.isDate(created, inSameDayAs: other.created)
    case .tags: Set(tags) != Set(other.tags)
    case .storagePath: storagePath != other.storagePath
    case .owner: owner != other.owner
    case .permissions: permissions != other.permissions
    case .customFields: Set(customFields.values) != Set(other.customFields.values)
    }
  }

  /// Takes over the values `other` has for `attributes`.
  public mutating func copy(_ attributes: Set<DocumentAttribute>, from other: Document) {
    for attribute in attributes {
      switch attribute {
      case .title: title = other.title
      case .asn: asn = other.asn
      case .documentType: documentType = other.documentType
      case .correspondent: correspondent = other.correspondent
      case .created: created = other.created
      case .tags: tags = other.tags
      case .storagePath: storagePath = other.storagePath
      case .owner: owner = other.owner
      case .permissions: permissions = other.permissions
      case .customFields: customFields = other.customFields
      }
    }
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

  public var changes: Set<DocumentAttribute> {
    edited.changedAttributes(from: saved)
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
