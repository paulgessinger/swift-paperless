//
//  ApiCustomField.swift
//  Networking
//

import DataModel
import os

// MARK: - Wire type for reading custom fields

struct ApiCustomField: Codable, Sendable {
  var id: UInt
  var name: String
  var data_type: CustomFieldDataType
  var extra_data: ApiCustomFieldExtraData?
  var document_count: UInt?
}

extension ApiCustomField {
  var domain: CustomField {
    CustomField(
      id: id,
      name: name,
      dataType: data_type,
      extraData: extra_data?.domain ?? CustomFieldExtraData(),
      documentCount: document_count
    )
  }
}

struct ApiCustomFieldExtraData: Codable, Sendable {
  var select_options: [ApiCustomFieldSelectOption]?
  var default_currency: String?
}

extension ApiCustomFieldExtraData {
  var domain: CustomFieldExtraData {
    CustomFieldExtraData(
      selectOptions: (select_options ?? []).compactMap(\.option),
      defaultCurrency: default_currency
    )
  }
}

/// One `select_options` element. Decodes to `nil` instead of throwing when
/// the element is not an `{id, label}` object, so one malformed field does
/// not fail the whole custom field list.
///
/// Paperless-ngx emits `null` elements for non-select fields that still
/// carry the key. Select fields that predate option ids (Paperless-ngx 2.13)
/// can still hold plain strings; those are dropped rather than given
/// invented ids, because documents reference legacy options by index.
struct ApiCustomFieldSelectOption: Codable, Sendable {
  var option: CustomFieldSelectOption?

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      option = nil
    } else if let option = try? container.decode(CustomFieldSelectOption.self) {
      self.option = option
    } else {
      Logger.networking.warning(
        "Skipping custom field select option that is not an {id, label} object"
      )
      option = nil
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(option)
  }
}
