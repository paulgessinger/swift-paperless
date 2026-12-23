//
//  BackendFeatures.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 01.01.26.
//

import Common

public enum BackendFeature {
  // Dedicated next ASN endpoint / 2.0.0
  case nextAsnEndpoint

  // `id__in` document filter / 2.0.0. Older backends ignore it and return
  // every document, so it must stay gated.
  case documentIDFilter

  // `remove_inbox_tags` on a document PATCH / 2.5.0. Older backends answer 200
  // and change nothing.
  // https://github.com/paperless-ngx/paperless-ngx/pull/5562
  case removeInboxTags

  // Dedicated tasks acknowledge endpoint / 2.14.0
  case taskAcknowledgeEndpoint

  // Creating, changing and deleting custom fields / API v7, 2.15.0
  // Select options are objects with stable ids there. Older backends take a list
  // of labels instead.
  case customFieldEditing

  // https://github.com/paperless-ngx/paperless-ngx/pull/10846 / 2.19.0
  case customFieldLongText

  // https://github.com/paperless-ngx/paperless-ngx/pull/10859 / 2.19.0
  case customFieldsOnCreate

  // https://github.com/paperless-ngx/paperless-ngx/pull/11411 / 2.20.0
  case dateFilterPreviousIntervals
  case dateFilterModified

  // https://github.com/paperless-ngx/paperless-ngx/pull/12142 / API v10, likely v3.0.0
  case savedViewNewVisibility

  // https://github.com/paperless-ngx/paperless-ngx/pull/12142 / API v10, likely v3.0.0
  case savedViewPermissions

  // https://github.com/paperless-ngx/paperless-ngx/pull/12584 / API v10, likely v3.0.0
  // Task list / detail endpoint wire shape: v10 wraps list responses in the
  // standard ListResponse envelope; older backends return a top-level array.
  case taskListEnvelope

  // https://github.com/paperless-ngx/paperless-ngx/pull/11884 / API v10, 3.0.0
  // Tantivy-backed `text` document filter parameter, which supersedes the
  // deprecated `title_content`. Older backends silently ignore unknown query
  // parameters, so sending `text` there would return every document instead of
  // the search results — this must stay gated.
  case tantivySimpleSearch

  // https://github.com/paperless-ngx/paperless-ngx/pull/13994 / 3.2.0
  // Older backends ignore the `has_duplicates` parameter and would return every
  // document as if filtered.
  case hasDuplicatesFilter

  // https://github.com/paperless-ngx/paperless-ngx/pull/14549 / 3.4.0
  // Relative date expressions ("30 days ago") as custom field query values.
  // Older backends reject them as invalid dates.
  case customFieldRelativeDates

  // https://github.com/paperless-ngx/paperless-ngx/pull/14709 / 3.5.0
  // Reading `/api/config/` requires `view_applicationconfiguration`; before,
  // any authenticated user could.
  case appConfigViewPermission

  // https://github.com/paperless-ngx/paperless-ngx/pull/14626 / 3.5.0
  // Notes carry a format; the web interface renders "markdown" ones. Older
  // backends ignore the field and store every note as plain text.
  case markdownNotes

  func isSupported(on backendVersion: Version, api apiVersion: UInt) -> Bool {
    switch self {
    case .nextAsnEndpoint, .documentIDFilter:
      backendVersion >= Version(2, 0, 0)
    case .removeInboxTags:
      backendVersion >= Version(2, 5, 0)
    case .taskAcknowledgeEndpoint:
      backendVersion >= Version(2, 14, 0)
    case .customFieldEditing:
      apiVersion >= 7 && backendVersion >= Version(2, 15, 0)
    case .customFieldsOnCreate, .customFieldLongText:
      backendVersion >= Version(2, 19, 0)
    case .dateFilterModified, .dateFilterPreviousIntervals:
      backendVersion >= Version(2, 20, 0)
    case .savedViewNewVisibility, .savedViewPermissions, .taskListEnvelope, .tantivySimpleSearch:
      apiVersion >= 10 || backendVersion >= Version(3, 0, 0)
    case .hasDuplicatesFilter:
      backendVersion >= Version(3, 2, 0)
    case .customFieldRelativeDates:
      backendVersion >= Version(3, 4, 0)
    case .appConfigViewPermission, .markdownNotes:
      backendVersion >= Version(3, 5, 0)
    }
  }
}
