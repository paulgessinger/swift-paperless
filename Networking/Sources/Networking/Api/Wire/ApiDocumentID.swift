//
//  ApiDocumentID.swift
//  Networking
//
//  The id-only (Tier-0) projection of the documents list (`?fields=id`). A
//  dedicated lightweight wire type rather than making every `ApiDocument` field
//  optional — that would gut the full-document decode contract. Used to
//  fetch a query's authoritative id list cheaply.
//

import Foundation

struct ApiDocumentID: Decodable, Sendable {
  let id: UInt
}
