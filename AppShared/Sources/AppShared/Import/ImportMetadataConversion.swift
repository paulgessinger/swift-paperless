import Common
import DataModel
import Foundation
import Persistence

/// The names of a server's elements by id, to store beside the ids an import
/// refers to.
public struct ImportElementNames: Sendable, Equatable {
  public var correspondents: [UInt: String]
  public var documentTypes: [UInt: String]
  public var storagePaths: [UInt: String]
  public var tags: [UInt: String]
  public var customFields: [UInt: String]

  public init(
    correspondents: [UInt: String] = [:], documentTypes: [UInt: String] = [:],
    storagePaths: [UInt: String] = [:], tags: [UInt: String] = [:],
    customFields: [UInt: String] = [:]
  ) {
    self.correspondents = correspondents
    self.documentTypes = documentTypes
    self.storagePaths = storagePaths
    self.tags = tags
    self.customFields = customFields
  }
}

extension ImportElementNames {
  /// The names as the store's active server has them now.
  @MainActor
  public init(store: DocumentStore) {
    self.init(
      correspondents: store.correspondents.mapValues(\.name),
      documentTypes: store.documentTypes.mapValues(\.name),
      storagePaths: store.storagePaths.mapValues(\.name),
      tags: store.tags.mapValues(\.name),
      customFields: store.customFields.mapValues(\.name))
  }
}

extension PendingImportMetadata {
  /// The metadata for `document` as edited in the form.
  ///
  /// An id `names` does not know keeps the name `previous` stored for it, so
  /// an element deleted on the server since still reads; without one it is
  /// shown by its id.
  public init(
    document: ProtoDocument, useOriginalFilename: Bool, names: ImportElementNames,
    previous: PendingImportMetadata? = nil
  ) {
    func reference(
      _ id: UInt?, in known: [UInt: String], previous: [Reference?]
    ) -> Reference? {
      guard let id else { return nil }
      let name =
        known[id] ?? previous.compactMap { $0 }.first { $0.id == id }?.name ?? "#\(id)"
      return Reference(id: id, name: name)
    }
    self.init(
      title: document.title, asn: document.asn, created: document.created,
      correspondent: reference(
        document.correspondent, in: names.correspondents, previous: [previous?.correspondent]),
      documentType: reference(
        document.documentType, in: names.documentTypes, previous: [previous?.documentType]),
      storagePath: reference(
        document.storagePath, in: names.storagePaths, previous: [previous?.storagePath]),
      tags: document.tags.compactMap {
        reference($0, in: names.tags, previous: previous?.tags ?? [])
      },
      customFields: document.customFields.values.compactMap { entry in
        reference(
          entry.field, in: names.customFields,
          previous: previous?.customFields.map(\.field) ?? []
        ).map { CustomFieldValue(field: $0, value: entry.value) }
      },
      useOriginalFilename: useOriginalFilename,
      reducesImages: previous?.reducesImages ?? false)
  }
}

/// What a new import starts with, remembered from the last one.
public struct ImportDefaults: Sendable {
  static let includeCreatedKey = "IncludeDocumentCreatedDate"
  static let useOriginalFilenameKey = "CreateDocumentUseOriginalTitle"
  static let reducesImagesKey = "ImportReducesImages"

  private nonisolated(unsafe) let defaults: UserDefaults

  public init(defaults: UserDefaults) {
    self.defaults = defaults
  }

  /// Over the app group's defaults, which the Share Extension shares.
  @MainActor public static var shared: ImportDefaults { ImportDefaults(defaults: .group) }

  /// Whether a new import gets today as its created date. On until the user
  /// removes the date from an import.
  public var includesCreated: Bool {
    get { defaults.object(forKey: Self.includeCreatedKey) as? Bool ?? true }
    nonmutating set { defaults.set(newValue, forKey: Self.includeCreatedKey) }
  }

  public var useOriginalFilename: Bool {
    get { defaults.bool(forKey: Self.useOriginalFilenameKey) }
    nonmutating set { defaults.set(newValue, forKey: Self.useOriginalFilenameKey) }
  }

  public var reducesImages: Bool {
    get { defaults.bool(forKey: Self.reducesImagesKey) }
    nonmutating set { defaults.set(newValue, forKey: Self.reducesImagesKey) }
  }

  /// The metadata a new draft starts with: the remembered choices and the
  /// server's default tags. The title is left to be taken from the filename.
  public func metadata(
    tags: [UInt], names: ImportElementNames, now: Date = .now
  ) -> PendingImportMetadata {
    PendingImportMetadata(
      created: includesCreated ? now : nil,
      tags: tags.compactMap { id in
        names.tags[id].map { PendingImportMetadata.Reference(id: id, name: $0) }
      },
      useOriginalFilename: useOriginalFilename, reducesImages: reducesImages)
  }
}

extension DocumentStore {
  /// The metadata a new import for the active server starts with.
  public func importDefaults() async -> PendingImportMetadata {
    ImportDefaults.shared.metadata(
      tags: await loadUploadDefaults()?.tags ?? [],
      names: ImportElementNames(tags: await storedTagNames()))
  }
}
