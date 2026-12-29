# Deep Links

Deep links open a document or trigger an action in Swift Paperless from outside the app, for example from Shortcuts, another app or a QR code.

## URL Structure

```
x-paperless://v1/<action>[?parameters]
```

`v1` is the version of the link format, and currently the only one. Values in the query need to be URL-encoded.

| Link | What it does |
|---|---|
| [`document/<id>`](#open-document) | Open a document |
| [`scan`](#scan-document) | Open the document scanner |
| [`set_filter`](#set-filter) | Filter, search or sort the document list |
| [`clear_filter`](#clear-filter) | Clear all filters |
| [`open_filter/<filter>`](#open-filter-settings) | Open one of the filter menus |
| [`close_filter`](#close-filter-settings) | Close any open filter menu |

## Choosing a server { #common-parameters }

If you use more than one server, add `server` to any link to switch to that server first.
{ #server-optional }

The value is the server address as you entered it in the app, without `https://`. It has to match exactly, including the port. If you have several accounts on the same server, put the username in front.

| Server | Parameter |
|---|---|
| `example.com` | `server=example.com` |
| `example.com:8000` | `server=example.com%3A8000` |
| `user@example.com` | `server=user%40example.com` |
| `user@example.com:8000` | `server=user%40example.com%3A8000` |

Without `server`, or if no server matches, the link applies to the active server.

## Supported Actions

### Open Document

```
x-paperless://v1/document/<id>[?edit=<value>]
```

`<id>` is the numeric ID of the document. Add `edit` to go straight to editing:

| `edit` | Result |
|---|---|
| `title`, `tags`, `asn`, `correspondent`, `documentType`, `date`, `storagePath`, `owner`, `customFields`, `notes` | Opens the editor for that field. The names are case-sensitive. |
| `true`, `1`, `yes` | Shows the editing panel on iPad. Has no effect on iPhone. Kept for older links; use a field name in new ones. |
| `false`, `0`, `no` | Closes the open editor, and the editing panel on iPad. |

If the document is already on screen, a link without `edit` also closes the open editor.

```
x-paperless://v1/document/123
x-paperless://v1/document/123?edit=tags
x-paperless://v1/document/123?edit=documentType&server=example.com
```

### Scan Document

```
x-paperless://v1/scan
```

### Clear Filter

```
x-paperless://v1/clear_filter
```

### Open Filter Settings

```
x-paperless://v1/open_filter/<filter>
```

`<filter>` is one of `tags`, `correspondent`, `documentType`, `storagePath`, `asn`, `date` or `customField`.

### Close Filter Settings

```
x-paperless://v1/close_filter
```

### Set Filter

```
x-paperless://v1/set_filter?<parameters>
```

You can combine any of the parameters below. Filters that aren't in the link stay as they are. To start from scratch, open a `clear_filter` link first.

For example, this shows documents from correspondent 4 that have both tag 1 and tag 2, oldest first:

```
x-paperless://v1/set_filter?correspondent=4&tags=1,2&tag_mode=all&sort_field=created&sort_order=asc
```

#### Tags { #tags-optional }

| Parameters | Documents shown |
|---|---|
| `tags=1,2,3` | With at least one of these tags |
| `tags=1,2,3&tag_mode=all` | With all of these tags |
| `tags=1,2,!3&tag_mode=all` | With tags 1 and 2, but not 3 |
| `tags=none` | Without any tags |
| `tags=any` | All (clears the tag filter) |

`tag_mode` is `any` or `all`, and defaults to `any`. Excluding tags with `!` only works with `tag_mode=all`.
{ #tag_mode-optional }

#### Correspondent, document type, storage path and owner { #correspondent-document_type-storage_path-owner-optional }

`correspondent`, `document_type`, `storage_path` and `owner` all work the same way:

| Example | Documents shown |
|---|---|
| `correspondent=1,2` | With one of these correspondents |
| `correspondent=!1,!2` | With none of these correspondents |
| `correspondent=none` | Without a correspondent |
| `correspondent=any` | All (clears the filter) |

You can't mix included and excluded IDs in one parameter.

#### Search { #search-and-search_mode-optional }

`search` sets the search text. `search_mode` sets where to search: `title`, `content`, `title_content` or `advanced`.

```
x-paperless://v1/set_filter?search=contract&search_mode=content
```

#### Archive serial number { #asn-asn_gt-asn_lt-optional }

| Parameter | Documents shown |
|---|---|
| `asn=123` | With this number |
| `asn_gt=100` | With a number above 100 |
| `asn_lt=100` | With a number below 100 |
| `asn=not_null` | With any number |
| `asn=null` | Without a number |
| `asn=any` | All (clears the filter) |

Use only one of these per link.

#### Dates { #date_created-date_added-date_modified-optional }

`date_created`, `date_added` and `date_modified` all work the same way:

| Example | Documents shown |
|---|---|
| `date_created=within_1w` | Created in the last week. `within_1m`, `within_3m` and `within_1y` also work. |
| `date_created_from=2024-01-01&date_created_to=2024-12-31` | Created between these dates. You can leave out either one. |
| `date_created=any` | All (clears the filter) |

#### Sorting { #sort_field-and-sort_order-optional }

`sort_order` is `asc` or `desc`. `sort_field` is one of:

- `title`, `created`, `added`, `modified`, `asn`, `correspondent`, `document_type`, `storage_path`, `owner`, `notes`, `page_count` or `score`
- `custom_field_<id>` for a custom field, for example `custom_field_12`

## Error Handling

If a link isn't valid, the app shows an "Invalid Deep Link" message that says which part is wrong.
