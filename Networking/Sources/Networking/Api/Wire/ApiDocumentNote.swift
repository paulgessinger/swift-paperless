//
//  ApiDocumentNote.swift
//  Networking
//

import DataModel
import Foundation

// MARK: - Wire type for document notes
//
// The /notes/ endpoint returns `user` as one of: a full user object, just an
// id, or null — all in the same field across backend versions. The custom
// decoder folds the variants down to `DocumentNote.User?`.

struct ApiDocumentNote: Decodable, Sendable {
  var id: UInt
  var note: String
  var created: Date
  var user: DocumentNote.User?
  var format: DocumentNote.Format

  // Required because of the custom init(from:) below (needed for the polymorphic
  // `user` field) — that opts out of Codable's auto-synthesized CodingKeys.
  enum CodingKeys: String, CodingKey {
    case id, note, created, user, format
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UInt.self, forKey: .id)
    note = try container.decode(String.self, forKey: .note)
    created = try container.decode(Date.self, forKey: .created)
    // Missing before paperless-ngx 3.5; an unknown format shows as plain text.
    format =
      (try? container.decodeIfPresent(String.self, forKey: .format))
      .flatMap(DocumentNote.Format.init(rawValue:)) ?? .plain

    if container.contains(.user) {
      if try container.decodeNil(forKey: .user) {
        user = nil
      } else if let userStruct = try? container.decode(DocumentNote.User.self, forKey: .user) {
        user = userStruct
      } else if let userId = try? container.decode(UInt.self, forKey: .user) {
        user = DocumentNote.User(id: userId, username: "")
      } else {
        user = nil
      }
    } else {
      user = nil
    }
  }
}

extension ApiDocumentNote {
  var domain: DocumentNote {
    DocumentNote(id: id, note: note, created: created, user: user, format: format)
  }
}

// MARK: - Wire type for creating a document note (POST body)

// Servers before paperless-ngx 3.5 ignore `format`.
struct ApiDocumentNoteCreate: Encodable, Sendable {
  var note: String
  var format: DocumentNote.Format

  init(from proto: ProtoDocument.Note) {
    note = proto.note
    format = proto.format
  }
}
