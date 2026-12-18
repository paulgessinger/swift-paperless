//
//  ApiDocumentAttributes.swift
//  Networking
//
//  The projection of the documents list that the document sweep compares
//  against the cached rows. Each field has the type it has in `ApiDocument`,
//  so a document decodes to the same values from either response.
//

import DataModel
import Foundation

struct ApiDocumentAttributes: Codable, Sendable {
  enum CodingKeys: String, CodingKey, CaseIterable {
    case id, modified, correspondent, document_type, storage_path, tags, owner, custom_fields
  }

  /// The `fields` value that requests exactly this type's properties.
  static let fields = CodingKeys.allCases.map(\.stringValue)

  var id: UInt
  var modified: Date?
  var correspondent: UInt?
  var document_type: UInt?
  var storage_path: UInt?
  var tags: [UInt]
  var owner: Owner?
  var custom_fields: CustomFieldRawEntryList?
}

extension ApiDocumentAttributes {
  var domain: DocumentAttributes {
    DocumentAttributes(
      id: id, modified: modified, correspondent: correspondent, documentType: document_type,
      storagePath: storage_path, owner: owner ?? .unset, tags: tags,
      customFields: custom_fields ?? CustomFieldRawEntryList())
  }
}
