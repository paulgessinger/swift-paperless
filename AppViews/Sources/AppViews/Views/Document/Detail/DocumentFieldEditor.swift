//
//  DocumentFieldEditor.swift
//  AppViews
//

import AppShared
import DataModel
import Foundation
import Observation

/// The fields the edit sheets change beyond those of ``DocumentProtocol``.
public protocol EditableDocument: DocumentProtocol {
  var title: String { get set }
  /// The created date. `nil` where the document has none; a document that
  /// always has one ignores setting `nil`.
  var editableCreated: Date? { get set }
}

extension Document: EditableDocument {
  public var editableCreated: Date? {
    get { created }
    set { if let newValue { created = newValue } }
  }
}

extension ProtoDocument: EditableDocument {
  public var editableCreated: Date? {
    get { created }
    set { created = newValue }
  }
}

/// What the per-field edit sheets edit: a document and the way to change it.
///
/// The sheets pass each change to ``edit(_:)``. A throw leaves the sheet open
/// and is shown as a mutation error.
@MainActor
public protocol DocumentFieldEditor: AnyObject, Observable, Sendable {
  associatedtype Subject: EditableDocument

  var store: DocumentStore { get }
  var document: Subject { get }
  /// Values the sheets offer as shortcuts.
  var suggestions: Suggestions { get }

  /// Applies `change` to the document. ``document`` keeps its values if that
  /// throws. Whether the change is also saved right away is up to the editor.
  func edit(_ change: (inout Subject) -> Void) async throws

  /// Whether the title may be saved empty.
  var allowsEmptyTitle: Bool { get }
  /// Whether the created date can be removed.
  var allowsRemovingCreated: Bool { get }
}

extension DocumentFieldEditor {
  public var allowsEmptyTitle: Bool { false }
  public var allowsRemovingCreated: Bool { false }
}
