//
//  ApiCustomField.swift
//  Networking
//

import DataModel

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
  // The API has been observed to emit `null` elements inside select_options
  // (see paperless-ngx behaviour with non-select fields that still carry the
  // key); declare each element optional and filter at .domain.
  var select_options: [CustomFieldSelectOption?]?
  var default_currency: String?
}

extension ApiCustomFieldExtraData {
  var domain: CustomFieldExtraData {
    CustomFieldExtraData(
      selectOptions: (select_options ?? []).compactMap { $0 },
      defaultCurrency: default_currency
    )
  }
}

// MARK: - Wire types for writing custom fields

/// The part of `extra_data` that belongs to the field's type. The server replaces
/// the whole object when it is sent, and keeps it when it is not.
enum ApiCustomFieldExtraDataWrite: Encodable, Sendable {
  struct SelectOption: Encodable, Sendable {
    // Omitted for a new option, so that the server generates one.
    var id: String?
    var label: String
  }

  case select([SelectOption])
  case currency(String?)

  private enum CodingKeys: String, CodingKey {
    case select_options
    case default_currency
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .select(let options):
      try container.encode(options, forKey: .select_options)
    case .currency(let currency):
      // Explicit null: this is how a currency is cleared.
      try container.encode(currency, forKey: .default_currency)
    }
  }

  init?(_ field: some CustomFieldProtocol) {
    switch field.dataType {
    case .select:
      self = .select(
        field.extraData.selectOptions.map {
          SelectOption(id: $0.id.isEmpty ? nil : $0.id, label: $0.label)
        })
    case .monetary:
      let currency = field.extraData.defaultCurrency ?? ""
      self = .currency(currency.isEmpty ? nil : currency)
    default:
      return nil
    }
  }
}

struct ApiCustomFieldCreate: Encodable, Sendable {
  var name: String
  var data_type: CustomFieldDataType
  var extra_data: ApiCustomFieldExtraDataWrite?
}

extension ApiCustomFieldCreate {
  init(from proto: ProtoCustomField) {
    self.init(
      name: proto.name,
      data_type: proto.dataType,
      extra_data: ApiCustomFieldExtraDataWrite(proto)
    )
  }
}

/// Leaves out `data_type`, which is fixed once the field exists.
struct ApiCustomFieldUpdate: Encodable, Sendable {
  var name: String
  var extra_data: ApiCustomFieldExtraDataWrite?
}

extension ApiCustomFieldUpdate {
  init(from field: CustomField) {
    self.init(
      name: field.name,
      // The server rejects any update of a select field without its options.
      extra_data: ApiCustomFieldExtraDataWrite(field)
    )
  }
}
