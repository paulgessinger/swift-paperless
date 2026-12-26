//
//  Endpoint.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 23.04.23.
//

import DataModel
import Foundation
import os

public struct Endpoint {
  public let path: String
  public let queryItems: [URLQueryItem]

  init(path: String, queryItems: [URLQueryItem] = []) {
    self.path = path
    self.queryItems = queryItems
  }
}

extension Endpoint {
  public static func root() -> Endpoint {
    Endpoint(path: "/api", queryItems: [])
  }

  public static let defaultDocumentPageSize: UInt = 250

  public func url(url: URL) -> URL? {
    // Break down the URL into components
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      Logger.networking.error("URL component decomposition for endpoint building failed")
      return nil
    }
    // Remove trailing slashes from the path
    components.path = components.path.replacingOccurrences(of: "/$", with: "")
    if components.url == nil {
      Logger.networking.error("URL trailing slash removal for endpoint building failed")
      return nil
    }
    var result = components.url!.appending(path: path, directoryHint: .isDirectory)
    if !queryItems.isEmpty {
      result.append(queryItems: queryItems)
    }

    // Normalize double slashes that may appear due to URL construction
    if var resultComponents = URLComponents(url: result, resolvingAgainstBaseURL: false) {
      resultComponents.path = resultComponents.path.replacingOccurrences(of: "//", with: "/")
      if let normalizedURL = resultComponents.url {
        result = normalizedURL
      }
    }

    Logger.networking.trace("URL for Endpoint \(path): \(result)")
    return result
  }
}

// MARK: - Misc endpoints
extension Endpoint {
  public static func customFields() -> Endpoint {
    Endpoint(
      path: "/api/custom_fields",
      queryItems: [URLQueryItem(name: "page_size", value: String(100_000))])
  }

  public static func createCustomField() -> Endpoint {
    Endpoint(path: "/api/custom_fields")
  }

  public static func customField(id: UInt) -> Endpoint {
    Endpoint(path: "/api/custom_fields/\(id)")
  }

  public static func searchAutocomplete(term: String, limit: UInt = 10) -> Endpoint {
    Endpoint(
      path: "/api/search/autocomplete",
      queryItems: [
        URLQueryItem(name: "term", value: term),
        URLQueryItem(name: "limit", value: String(limit)),
      ]
    )
  }

  public static func appConfiguration() -> Endpoint {
    Endpoint(path: "/api/config")
  }

  public static func remoteVersion() -> Endpoint {
    Endpoint(path: "/api/remote_version")
  }
}

// MARK: - Document related endpoints
extension Endpoint {
  /// - Parameter stableOrdering: append `id` as a secondary ordering key. Every
  ///   sort field the UI offers is non-unique (`created`, `modified`, `title`, …),
  ///   and page-offset paging over a non-unique ordering can drop or repeat rows
  ///   across page boundaries. Needed whenever the *whole* answer is paged and
  ///   the caller keeps the order; pointless for a single page. Not applied to
  ///   custom field sorts: paperless-ngx parses everything after
  ///   `custom_field_` as the field id, so `custom_field_5,id` is a 500. Those
  ///   orderings stay non-unique.
  public static func documents(
    page: UInt, filter: FilterState, pageSize: UInt = Self.defaultDocumentPageSize,
    searchApi: FilterState.SearchApi = .legacy,
    fields: [String]? = nil,
    fullPerms: Bool = true,
    stableOrdering: Bool = false
  ) -> Endpoint {
    let endpoint = documents(
      page: page, rules: filter.rules(for: searchApi), pageSize: pageSize, fields: fields,
      fullPerms: fullPerms)

    // `ordering` is a comma-separated list, most significant first. Built as
    // terms and deduped on the *field* (ignoring the `-` direction prefix), so
    // a query already sorted on `id` doesn't ask for it twice — and so adding
    // another tiebreak later doesn't need another special case.
    var terms = [
      filter.sortOrder.reverse ? "-\(filter.sortField.rawValue)" : filter.sortField.rawValue
    ]
    if stableOrdering, !filter.sortField.isCustomField {
      terms.append("id")
    }
    var seenFields = Set<String>()
    let ordering =
      terms
      .filter { seenFields.insert($0.hasPrefix("-") ? String($0.dropFirst()) : $0).inserted }
      .joined(separator: ",")

    let queryItems = endpoint.queryItems + [.init(name: "ordering", value: ordering)]

    return Endpoint(path: endpoint.path, queryItems: queryItems)
  }

  /// - Parameter fields: optional field projection (paperless-ngx `?fields=`).
  ///   `["id"]` yields the cheap id-only (Tier-0) response used by the
  ///   deletion-reconcile sweep; `nil` returns the full list shape.
  /// - Parameter fullPerms: request expanded object permissions. Rows that get
  ///   cached need it, because permissions have to be evaluated offline. Probes
  ///   that only read `count` or one id should pass `false`.
  ///
  /// `full_perms=true` is an *exchange*, not an addition: paperless-ngx's
  /// `OwnedObjectSerializer` pops `user_can_change` (and
  /// `is_shared_by_requester`) when it is set, and pops `permissions` when it
  /// isn't. So a full-perms row carries `permissions` and no `user_can_change`.
  /// Servers before 3.0.1 also run four permission-table queries per row for it,
  /// so a page costs 4 × `pageSize` extra queries there; later servers batch
  /// them per page. The app requests it anyway: change checks match
  /// `permissions.change` users and groups, the permission and owner editors
  /// need the sets, and cached rows are replaced whole, so a row without
  /// `permissions` would wipe them. Measurements are on #690.
  public static func documents(
    page: UInt, rules: [FilterRule] = [], pageSize: UInt = Self.defaultDocumentPageSize,
    fields: [String]? = nil,
    fullPerms: Bool = true
  ) -> Endpoint {
    var queryItems = [
      URLQueryItem(name: "page", value: String(page)),
      URLQueryItem(name: "truncate_content", value: "true"),
      URLQueryItem(name: "page_size", value: String(pageSize)),
    ]

    if let fields, !fields.isEmpty {
      queryItems.append(URLQueryItem(name: "fields", value: fields.joined(separator: ",")))
    } else if fullPerms {
      // Full list shape ⇒ pull object detail in bulk, so a cached row can be
      // permission-checked offline.
      queryItems.append(URLQueryItem(name: "full_perms", value: "true"))
    }

    queryItems += FilterRule.queryItems(for: rules)

    return Endpoint(
      path: "/api/documents",
      queryItems: queryItems
    )
  }

  /// A page of the documents modified after `instant`, oldest change first,
  /// full shape.
  ///
  /// `modified__gt` carries the bound, one second early: the comparison is
  /// strict, and documents modified exactly at `instant` must be returned too.
  /// `modified__date__gt` is a guard for a server that ignores `modified__gt`.
  /// The server compares that one as a calendar date in its own time zone, so
  /// it is the GMT date two days before the instant, which is earlier than the
  /// instant's date in every time zone.
  public static func documents(
    page: UInt, modifiedAfter instant: Date, pageSize: UInt = Self.defaultDocumentPageSize
  ) -> Endpoint {
    let endpoint = documents(page: page, pageSize: pageSize)
    // Both formatters write GMT, the default of `ISO8601DateFormatter`.
    let timestamp = ISO8601DateFormatter()
    timestamp.formatOptions = [.withInternetDateTime]
    let day = ISO8601DateFormatter()
    day.formatOptions = [.withFullDate]
    return Endpoint(
      path: endpoint.path,
      queryItems: endpoint.queryItems + [
        .init(name: "modified__gt", value: timestamp.string(from: instant.addingTimeInterval(-1))),
        .init(
          name: "modified__date__gt",
          value: day.string(from: instant.addingTimeInterval(-2 * 86400))),
        // `id` gives documents with equal timestamps a fixed order across pages.
        .init(name: "ordering", value: "modified,id"),
      ])
  }

  /// The first page of the attribute projection of the documents matching
  /// `filter`, 25,000 to a page. Ordered by `id`, which is unique: the result
  /// is consumed as a set, and paging a non-unique ordering drops rows across
  /// page boundaries.
  static func documentAttributes(
    filter: FilterState, searchApi: FilterState.SearchApi = .legacy
  ) -> Endpoint {
    var filter = filter
    filter.sortField = .other("id")
    filter.sortOrder = .ascending
    return documents(
      page: 1, filter: filter, pageSize: 25000, searchApi: searchApi,
      fields: ApiDocumentAttributes.fields)
  }

  /// One page holding the documents with the given ids, full shape. Needs
  /// ``BackendFeature/documentIDFilter``.
  /// The id of the document whose original file has the given checksum.
  public static func documents(checksum: String) -> Endpoint {
    Endpoint(
      path: "/api/documents",
      queryItems: [
        URLQueryItem(name: "checksum__iexact", value: checksum),
        URLQueryItem(name: "fields", value: "id"),
        URLQueryItem(name: "page_size", value: "1"),
      ])
  }

  public static func documents(ids: [UInt]) -> Endpoint {
    let endpoint = documents(page: 1, pageSize: UInt(max(ids.count, 1)))
    let idList = ids.map(String.init).joined(separator: ",")
    return Endpoint(
      path: endpoint.path, queryItems: endpoint.queryItems + [.init(name: "id__in", value: idList)])
  }

  /// One page holding the full text of the documents with the given ids,
  /// with what it is filed under: no truncation, and no other fields. Needs
  /// ``BackendFeature/documentIDFilter``.
  public static func documentContents(ids: [UInt]) -> Endpoint {
    Endpoint(
      path: "/api/documents",
      queryItems: [
        URLQueryItem(name: "page", value: "1"),
        URLQueryItem(name: "page_size", value: String(max(ids.count, 1))),
        URLQueryItem(name: "fields", value: "id,modified,versions,content"),
        URLQueryItem(name: "id__in", value: ids.map(String.init).joined(separator: ",")),
      ])
  }

  public static func document(id: UInt, fullPerms: Bool = true) -> Endpoint {
    var queryItems: [URLQueryItem] = []

    if fullPerms {
      queryItems.append(URLQueryItem(name: "full_perms", value: "true"))
    }

    return Endpoint(
      path: "/api/documents/\(id)",
      queryItems: queryItems)
  }

  public static func metadata(documentId: UInt) -> Endpoint {
    Endpoint(path: "/api/documents/\(documentId)/metadata", queryItems: [])
  }

  public static func notes(documentId: UInt) -> Endpoint {
    Endpoint(path: "/api/documents/\(documentId)/notes", queryItems: [])
  }

  public static func note(documentId: UInt, noteId: UInt) -> Endpoint {
    Endpoint(
      path: "/api/documents/\(documentId)/notes",
      queryItems: [URLQueryItem(name: "id", value: String(noteId))])
  }

  public static func thumbnail(documentId: UInt, version: UInt? = nil) -> Endpoint {
    var queryItems: [URLQueryItem] = []
    if let version {
      queryItems.append(URLQueryItem(name: "version", value: String(version)))
    }
    return Endpoint(path: "/api/documents/\(documentId)/thumb", queryItems: queryItems)
  }

  public static func download(
    documentId: UInt, original: Bool = false, version: UInt? = nil
  ) -> Endpoint {
    var queryItems: [URLQueryItem] = []
    if original {
      queryItems.append(URLQueryItem(name: "original", value: "true"))
    }
    if let version {
      queryItems.append(URLQueryItem(name: "version", value: String(version)))
    }
    return Endpoint(path: "/api/documents/\(documentId)/download", queryItems: queryItems)
  }

  /// Serves the same file as ``download(documentId:original:version:)``, but
  /// answers `If-None-Match` against the file's checksum with a 304.
  public static func preview(
    documentId: UInt, original: Bool = false, version: UInt? = nil
  ) -> Endpoint {
    let download = download(documentId: documentId, original: original, version: version)
    return Endpoint(
      path: "/api/documents/\(documentId)/preview", queryItems: download.queryItems)
  }

  public static func suggestions(documentId: UInt) -> Endpoint {
    Endpoint(path: "/api/documents/\(documentId)/suggestions", queryItems: [])
  }

  public static func nextAsn() -> Endpoint {
    Endpoint(path: "/api/documents/next_asn", queryItems: [])
  }

  public static func createDocument() -> Endpoint {
    Endpoint(path: "/api/documents/post_document", queryItems: [])
  }

  public static func shareLinks(documentId: UInt) -> Endpoint {
    Endpoint(path: "/api/documents/\(documentId)/share_links")
  }

  /// The web UI route for a document, *not* an API endpoint. This is what a user
  /// gets when sharing the "document link", so it has to be openable in a browser.
  public static func documentPage(documentId: UInt) -> Endpoint {
    Endpoint(path: "/documents/\(documentId)")
  }
}

// MARK: - Correspondents related endpoints
extension Endpoint {
  public static func correspondents() -> Endpoint {
    Endpoint(
      path: "/api/correspondents",
      queryItems: [URLQueryItem(name: "page_size", value: String(100_000))])
  }

  public static func createCorrespondent() -> Endpoint {
    Endpoint(path: "/api/correspondents")
  }

  public static func correspondent(id: UInt) -> Endpoint {
    Endpoint(path: "/api/correspondents/\(id)")
  }
}

// MARK: - Document type related endpoints
extension Endpoint {

  public static func documentTypes() -> Endpoint {
    Endpoint(
      path: "/api/document_types",
      queryItems: [URLQueryItem(name: "page_size", value: String(100_000))])
  }

  public static func createDocumentType() -> Endpoint {
    Endpoint(path: "/api/document_types")
  }

  public static func documentType(id: UInt) -> Endpoint {
    Endpoint(path: "/api/document_types/\(id)")
  }

}

// MARK: - Tag related endpoints
extension Endpoint {
  public static func tags() -> Endpoint {
    Endpoint(
      path: "/api/tags", queryItems: [URLQueryItem(name: "page_size", value: String(100_000))])
  }

  public static func createTag() -> Endpoint {
    Endpoint(path: "/api/tags", queryItems: [])
  }

  public static func tag(id: UInt) -> Endpoint {
    Endpoint(path: "/api/tags/\(id)")
  }
}

// MARK: - Saved view related endpoints
extension Endpoint {
  public static func savedViews() -> Endpoint {
    Endpoint(
      path: "/api/saved_views",
      queryItems: [URLQueryItem(name: "page_size", value: String(100_000))])
  }

  public static func createSavedView() -> Endpoint {
    Endpoint(
      path: "/api/saved_views",
      queryItems: [])
  }

  public static func savedView(id: UInt) -> Endpoint {
    Endpoint(
      path: "/api/saved_views/\(id)",
      queryItems: [])
  }
}

// MARK: - Storage path related endpoints
extension Endpoint {
  public static func storagePaths() -> Endpoint {
    Endpoint(
      path: "/api/storage_paths",
      queryItems: [URLQueryItem(name: "page_size", value: String(100_000))])
  }

  public static func createStoragePath() -> Endpoint {
    Endpoint(path: "/api/storage_paths")
  }

  public static func storagePath(id: UInt) -> Endpoint {
    Endpoint(path: "/api/storage_paths/\(id)")
  }
}

// MARK: - User & group related endpoints
extension Endpoint {
  public static func users() -> Endpoint {
    Endpoint(
      path: "/api/users",
      queryItems: [URLQueryItem(name: "page_size", value: String(100_000))])
  }

  public static func groups() -> Endpoint {
    Endpoint(
      path: "/api/groups",
      queryItems: [URLQueryItem(name: "page_size", value: String(100_000))])
  }

  public static func uiSettings() -> Endpoint {
    Endpoint(path: "/api/ui_settings")
  }
}

// MARK: - Task related endpoints
extension Endpoint {
  public static func tasks(
    name: TaskName? = nil, acknowledged: Bool = false, pageSize: UInt = 100_000
  ) -> Endpoint {
    var queryItems: [URLQueryItem] = []
    if let name {
      // https://github.com/paperless-ngx/paperless-ngx/pull/12584 renamed `task_name`
      // to `task_type`. Send both: pre-#12584 servers read `task_name` and ignore
      // `task_type`; #12584 servers do the opposite. Values are identical so neither
      // server can observe a conflict.
      queryItems.append(URLQueryItem(name: "task_name", value: name.rawValue))
      queryItems.append(URLQueryItem(name: "task_type", value: name.rawValue))
    }
    queryItems.append(URLQueryItem(name: "acknowledged", value: acknowledged ? "true" : "false"))
    queryItems.append(URLQueryItem(name: "page_size", value: String(pageSize)))
    return Endpoint(path: "/api/tasks", queryItems: queryItems)
  }

  /// The task with the given Celery id, acknowledged or not. A list with at
  /// most one element.
  public static func tasks(taskID: UUID) -> Endpoint {
    // Celery ids are lowercase and the filter matches exactly.
    Endpoint(
      path: "/api/tasks",
      queryItems: [URLQueryItem(name: "task_id", value: taskID.uuidString.lowercased())])
  }

  public static func task(id: UInt) -> Endpoint {
    Endpoint(path: "/api/tasks/\(id)")
  }

  public static func acknowlegdeTasksV1() -> Endpoint {
    Endpoint(path: "/api/acknowledge_tasks")
  }

  // https://github.com/paperless-ngx/paperless-ngx/pull/8195
  public static func acknowlegdeTasks() -> Endpoint {
    Endpoint(path: "/api/tasks/acknowledge")
  }
}

// MARK: - Share link related endpoints
extension Endpoint {
  public static func createShareLink() -> Endpoint {
    Endpoint(path: "/api/share_links")
  }

  public static func shareLink(id: UInt) -> Endpoint {
    Endpoint(path: "/api/share_links/\(id)")
  }

  public static func publicUrl(forShareLink shareLink: ShareLink) -> Endpoint {
    Endpoint(path: "/share/\(shareLink.slug)")
  }
}

// MARK: - Trash related endpoints
extension Endpoint {
  public static func trash() -> Endpoint {
    Endpoint(path: "/api/trash")
  }

  public static func trash(
    page: UInt, pageSize: UInt = Self.defaultDocumentPageSize
  ) -> Endpoint {
    let queryItems = [
      URLQueryItem(name: "page", value: String(page)),
      URLQueryItem(name: "page_size", value: String(pageSize)),
    ]

    return Endpoint(
      path: "/api/trash",
      queryItems: queryItems
    )
  }
}
