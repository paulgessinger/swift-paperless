import Foundation
import Persistence
import UniformTypeIdentifiers

public enum ImportBatchError: Error, Equatable {
  /// Fewer imports or files than the operation needs.
  case nothingToDo
  case differentServers
  /// Only images can be combined into one document, each of them one page.
  case notImages
}

/// How a selection of files becomes documents.
public enum ImportGrouping {
  /// Whether the choice between one PDF and separate documents exists: more
  /// than one file, and all of them images of one page.
  public static func canCombine(_ sources: [ImportSource]) -> Bool {
    sources.count > 1
      && sources.allSatisfy { source in
        guard let type = type(of: source), type.conforms(to: .image) else { return false }
        return ImportFileStore.pageCount(of: source.url, type: type) == 1
      }
  }

  /// The documents for `sources`, as ``ImportStore/createDrafts`` takes them.
  /// A selection of only images is one document if `combineImages` is set;
  /// anything else, a mixed selection included, is one document per file.
  public static func documents(
    for sources: [ImportSource], combineImages: Bool
  ) -> [[ImportSource]] {
    combineImages && canCombine(sources) ? [sources] : sources.map { [$0] }
  }

  private static func type(of source: ImportSource) -> UTType? {
    source.type
      ?? (try? source.url.resourceValues(forKeys: [.contentTypeKey]).contentType)
      ?? UTType(
        filenameExtension: ((source.filename ?? source.url.lastPathComponent) as NSString)
          .pathExtension)
  }
}

/// What drafts were before they were combined, for taking them apart again.
public struct ImportCombination: Sendable {
  /// Each file's draft, in the order of the combined draft's files.
  private(set) var parts: [PendingImportMetadata]
  /// The combined draft's metadata at the start.
  private(set) var combined: PendingImportMetadata

  /// `nil` if a draft had several files, which no longer has a part each.
  public init?(of drafts: [PendingImport], as combined: PendingImport) {
    guard drafts.allSatisfy({ $0.files.count == 1 }) else { return nil }
    parts = drafts.map(\.record.metadata)
    self.combined = combined.record.metadata
  }

  /// Follows the combined draft to another server, see
  /// ``ImportStore/move(_:to:tags:)``.
  public mutating func move(tags: [PendingImportMetadata.Reference]) {
    parts = parts.map { $0.moved(tags: tags) }
    combined = combined.moved(tags: tags)
  }

  /// The metadata of the file at `index`: its draft's own, with what was
  /// changed while combined, whose metadata is now `metadata`.
  func part(_ index: Int, after metadata: PendingImportMetadata) -> PendingImportMetadata {
    var part = parts[index]
    let asn = part.asn
    part.apply(changesFrom: combined, to: metadata)
    if metadata.reducesImages != combined.reducesImages {
      part.reducesImages = metadata.reducesImages
    }
    // An archive serial number belongs to one document.
    if index > 0 { part.asn = asn }
    return part
  }
}

extension PendingImportMetadata {
  /// What stays on another server: the title, the date, the filename choice and
  /// the size of the images.
  /// Everything else refers to the old one and is replaced by `tags`.
  fileprivate func moved(tags: [Reference]) -> PendingImportMetadata {
    PendingImportMetadata(
      title: title, created: created, tags: tags, useOriginalFilename: useOriginalFilename,
      reducesImages: reducesImages)
  }
}

/// Operations over several drafts at once.
extension ImportStore {
  /// Makes the changes from `old` to `new` on each draft, see
  /// ``Persistence/PendingImportMetadata/apply(changesFrom:to:)``, and sets
  /// the title from `titles` where it names the draft. All or none; throws
  /// ``ImportTransitionError`` if one is not a draft, or not of `serverID`.
  /// - Returns: the changed drafts, in the order of `ids`.
  @discardableResult
  public func applyShared(
    changesFrom old: PendingImportMetadata, to new: PendingImportMetadata,
    titles: [UUID: String] = [:], drafts ids: [UUID], of serverID: UUID
  ) async throws -> [PendingImportRecord] {
    let date = now()
    return try await database.updatePendingImports(ids: ids) { record in
      try Self.checkDraft(record, of: serverID)
      record.metadata.apply(changesFrom: old, to: new)
      if let title = titles[record.id] { record.metadata.title = title }
      record.updatedAt = date
    }
  }

  /// Sets whether smaller copies of the drafts' images are uploaded, all or
  /// none. Throws ``ImportTransitionError`` if one is not a draft, or not of
  /// `serverID`.
  /// - Returns: the changed drafts, in the order of `ids`.
  @discardableResult
  public func setReducesImages(
    _ value: Bool, drafts ids: [UUID], of serverID: UUID
  ) async throws -> [PendingImportRecord] {
    let date = now()
    return try await database.updatePendingImports(ids: ids) { record in
      try Self.checkDraft(record, of: serverID)
      record.metadata.reducesImages = value
      record.updatedAt = date
    }
  }

  /// Moves drafts to another server. They keep their title, date, filename
  /// choice and size of the images; everything else refers to the old server and is replaced by
  /// `tags`. All or none; throws ``ImportTransitionError/notADraft(_:)`` if
  /// one is not a draft.
  /// - Returns: the moved drafts, in the order of `ids`.
  @discardableResult
  public func move(
    _ ids: [UUID], to serverID: UUID, tags: [PendingImportMetadata.Reference]
  ) async throws -> [PendingImportRecord] {
    let date = now()
    return try await database.updatePendingImports(ids: ids) { record in
      guard record.state == .draft else {
        throw ImportTransitionError.notADraft(record.state)
      }
      record.serverId = serverID
      record.metadata = record.metadata.moved(tags: tags)
      record.updatedAt = date
    }
  }

  /// Whether the drafts can become one document: same server, more than one
  /// file between them, all images of one page. The pages of a scan belong
  /// together, so a scan is never combined with others.
  public static func canCombine(_ drafts: [PendingImport]) -> Bool {
    (try? checkCombinable(drafts)) != nil
  }

  private static func checkCombinable(_ drafts: [PendingImport]) throws(ImportBatchError) {
    let files = drafts.flatMap(\.files)
    guard files.count > 1 else { throw .nothingToDo }
    guard Set(drafts.map(\.record.serverId)).count == 1 else { throw .differentServers }
    guard files.allSatisfy({ $0.isImage && $0.pageCount ?? 1 == 1 }),
      !drafts.contains(where: \.isScan)
    else { throw .notImages }
  }

  /// Replaces image drafts by one draft holding all their files, in the order
  /// of `ids`, to be uploaded as one PDF. It takes the first draft's metadata
  /// and place, and smaller images only if all drafts have them.
  ///
  /// Throws ``PendingImportError/unexpectedState(_:_:)`` if one is no longer
  /// a draft, and leaves everything as it was.
  public func combine(_ ids: [UUID]) async throws -> PendingImport {
    let drafts = try await imports(ids)
    try Self.checkCombinable(drafts)
    let first = drafts[0].record
    var metadata = first.metadata
    metadata.reducesImages = drafts.allSatisfy(\.record.metadata.reducesImages)
    let record = PendingImportRecord(
      serverId: first.serverId, origin: first.origin, sourceApp: first.sourceApp,
      batchId: first.batchId, batchPosition: first.batchPosition, metadata: metadata,
      createdAt: first.createdAt)
    let combined = PendingImport(
      record: record, files: try files.adopt(drafts.flatMap(\.files), importID: record.id))
    try await replace(drafts, with: [combined])
    return combined
  }

  /// Replaces a draft of several files by one draft per file, each titled
  /// after its file and otherwise with the same metadata, or with what the
  /// drafts had before they were combined if `combination` tells.
  public func split(
    _ id: UUID, restoring combination: ImportCombination? = nil
  ) async throws -> [PendingImport] {
    let draft = try await imports([id])[0]
    guard draft.files.count > 1 else { throw ImportBatchError.nothingToDo }
    // Without a batch of its own the parts become one.
    let batchID = draft.record.batchId ?? UUID()
    var parts: [PendingImport] = []
    do {
      for (index, file) in draft.files.enumerated() {
        var record = PendingImportRecord(
          serverId: draft.record.serverId, origin: draft.record.origin,
          sourceApp: draft.record.sourceApp, batchId: batchID,
          batchPosition: draft.record.batchPosition, metadata: draft.record.metadata,
          createdAt: draft.record.createdAt)
        if let combination, combination.parts.count == draft.files.count {
          record.metadata = combination.part(index, after: draft.record.metadata)
        } else {
          record.metadata.title = (file.originalFilename as NSString).deletingPathExtension
          // An archive serial number belongs to one document.
          if index > 0 { record.metadata.asn = nil }
        }
        parts.append(
          PendingImport(record: record, files: try files.adopt([file], importID: record.id)))
      }
    } catch {
      for part in parts {
        files.remove(importID: part.id)
      }
      throw error
    }
    try await replace([draft], with: parts)
    return parts
  }

  /// The imports with the given ids, in that order.
  private func imports(_ ids: [UUID]) async throws -> [PendingImport] {
    var result: [PendingImport] = []
    for id in ids {
      guard let pending = try await database.pendingImport(id: id) else {
        throw PendingImportError.notFound(id)
      }
      result.append(pending)
    }
    return result
  }

  /// Swaps drafts for others that adopted their files. The new directories
  /// are complete before the rows change and the old ones go after, so a row
  /// always has its files.
  private func replace(_ old: [PendingImport], with new: [PendingImport]) async throws {
    do {
      try await database.replacePendingImports(
        deleting: old.map(\.id), inserting: new, requiring: .draft)
    } catch {
      for pending in new {
        files.remove(importID: pending.id)
      }
      throw error
    }
    for pending in new {
      files.finishIngest(importID: pending.id)
    }
    for pending in old {
      files.remove(importID: pending.id)
    }
  }
}
