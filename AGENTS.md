# Repository Guidelines

Instructions for coding agents working in this repository. Task-specific
workflows live as skills in `.agents/skills/`.

## Project overview

Swift Paperless is a native iOS app for Paperless-ngx, a self-hosted document
management system. It is written in Swift with SwiftUI and split into local
Swift packages plus a thin app target and a share extension.

## Commands

The `Justfile` is the entry point; `just --list` shows every recipe.

- `just generate` - Generate `swift-paperless.xcodeproj` from `project.yml` with
  XcodeGen. The project file is gitignored, so run this after cloning and
  whenever files are added, removed, or moved.
- `just resolve-packages` - Update the lockfiles: the app's `Package.resolved`,
  the one file under `swift-paperless.xcodeproj` that is tracked, and each
  package's own. CI and TestFlight builds use exactly the app's versions and the
  package tests their package's, so commit them after changing a dependency.
- `just build [os] [device]` - Build the app for the iOS Simulator. The defaults
  are at the `build` recipe in the `Justfile`.
- `just test` - Run the unit tests of all host-testable packages.
- `just test-tools` - Run the Python tooling tests with coverage.
- `just lint` - Format Swift files with `swift-format` and fix whitespace and
  end-of-file newlines. The same checks run as pre-commit hooks
  (`.pre-commit-config.yaml`).
- `just docs-serve` / `just docs` - Serve or build the documentation site.

To build and run the app with other tooling, use the project
`swift-paperless.xcodeproj` (there is no workspace), the scheme
`swift-paperless`, and the bundle id `com.paulgessinger.swift-paperless`. The
other schemes belong to the packages. Use a simulator that already exists on the
machine, on the newest installed iOS runtime, rather than creating one.

## Architecture

### Packages

1. `Common/` - Shared utilities, color and date handling, logging, macros, and
   common protocols.
2. `DataModel/` - Core data models, filter state, query types, and business
   logic types.
3. `Networking/` - API communication, repositories, and network error handling.
   Depends on `Common` and `DataModel`.
4. `Persistence/` - Local SQLite database (GRDB), schema migrations, and
   connection records.
5. `Scanning/` - Network scanner discovery and scanning (eSCL).
6. `AppShared/` - The non-UI app layer shared between the app and the share
   extension: `DocumentStore`, `ServerProjection`, `CachingRepository`,
   `ConnectionManager`, `ServerSession`/`SyncEngine`, `ErrorController`,
   `FilterModel`, and the localization catalogs. Must not reference anything in
   `AppViews`.
7. `AppViews/` - SwiftUI views, `AttachmentManager`, and view utilities shared
   between the app and the share extension. iOS-only. Depends on `AppShared`.

The app target `swift-paperless/` is the shell only: `@main`, `AppDelegate`,
`RouteManager`, and the screens that cannot run in an extension (login,
settings, document detail editing). `ShareExtension/` is the share extension.

`AppShared` and `AppViews` are extension-API-safe: they must not use APIs that
are unavailable in app extensions, such as `UIApplication.shared`. Symbols used
across a package boundary are `public`.

All packages use the Swift 6 language mode with strict concurrency and support
iOS 17.2+. All but `AppViews` also build for macOS 14+, which is what makes them
testable on the host.

### Views

Views are grouped by feature under `AppViews/Sources/AppViews/Views/` and
`swift-paperless/Views/`, for example `Document/`, `Filter/`, `Login/`,
`Settings/`, `CustomFields/`, and `Import/`.

## Testing

Unit tests live in the host-testable packages and use Swift Testing:

- `SWP_MACRO_TESTS=1 swift test --package-path Common` (the variable adds the
  macro tests; see `Common/Package.swift`)
- `swift test --package-path DataModel`
- `swift test --package-path Networking`
- `swift test --package-path Persistence`
- `swift test --package-path Scanning`
- `swift test --package-path AppShared`

`AppViews` has no test target, and the app project only carries the
`swift-paperlessUITests` UI-automation target. Logic that needs unit tests
belongs in `AppShared` or below, not in `AppViews` or the app target.

`AppShared/Tests/AppSharedTests/Support/StoreHarness.swift` builds a
production-shaped `DocumentStore` over an in-memory database. Projection reads
land a main-actor hop after a write, so use its `waitUntil` helper rather than
asserting immediately.

Test fixtures for the data model are in `DataModel/Tests/DataModelTests/Data/`.

To tie a test to an issue, use the `.bug` trait:

```swift
@Test("Engine starts", .bug("https://example.com/issues/67890", id: 67890))
func engineStarts() async { … }
```

### Python tooling

Every Python tool outside `telemetry-collector/` (the `swpngx` package,
`scripts/*.py`, `.ci/*.py`, `bump.py`, and the docs build) runs from the uv
project in `scripts/`, so its dependencies are locked in `scripts/uv.lock`.
Run tools with `uv run --project scripts …`, and add a new tool's dependencies
to that project rather than to a PEP 723 header, which Dependabot cannot see.

`just test-tools` runs their pytest suite in `scripts/tests/` with coverage.
The tests are offline: stub GitHub, App Store Connect, Xcode, the simulator and
the network.

## Localization

All UI strings are in String Catalogs under
`AppShared/Sources/AppShared/Resources/Localization/`. Swift code uses generated
symbols, one accessor per catalog:

```swift
Text(.settings(.offlineSyncTitle))
Text(.app(.documentTypeEditTitle))
```

`docs/development/localization.md` covers the Crowdin workflow, how to write
translator comments, and the per-language tone and glossary. Read it before
adding or changing strings.

Text that only appears in debug menus stays in hardcoded English
(`Text(verbatim:)`) and does not go into a catalog.

## Changelog notes

`changelog.d/` holds the user-facing notes for the current marketing version.
Each build's TestFlight notes and GitHub prerelease body, which the in-app
What's New screen shows, are the lines added to this directory since the
previous build tag (`scripts/changelog.py`).

- Every user-facing change adds a new file named after the change in kebab case
  (`changelog.d/default-upload-tags.md`). Internal refactors and fixes users
  cannot notice get none.
- The file holds one or more `- ` bullets, one line each, in plain text: no
  headings, Markdown links, or emoji (App Store Connect rejects emoji).
- Write for users: describe what they see or can now do, not the code. Follow
  the style of the existing files, for example
  `- Sorting documents or a saved view by a custom field no longer fails with a server error`.
- Add a new file rather than editing another change's file, so pull requests
  never conflict. A bullet edited after a build has published it counts as new
  and is published again; fix published notes on the GitHub release instead.
- A fix for a release branch gets the same file on `main` and on
  `release/vX.Y`.
- The files are deleted only when `MARKETING_VERSION` is bumped for the next
  version, never at build time.
- `just beta-notes [ref]` previews the notes the next build would publish.

## Conventions

- **Changelog**: see [Changelog notes](#changelog-notes).
- **Commits and pull request titles** follow Conventional Commits, for example
  `fix(offline): …` or `feat: …`.
- **Issue references**: write `Part of #123` for an issue that tracks several
  changes. `Fixes`, `Closes`, and `Resolves` close the whole issue on merge.
- **Database migrations** are forward-only once a build has shipped: add a new
  migration instead of editing one that a TestFlight or App Store build already
  carries. Keep new ones backward compatible, so an older build can still open
  the database: the rules are in the doc comment of `Migrations`
  (`Persistence/Sources/Persistence/Migrations/Migrations.swift`).
- **API wire types** in `Networking/` use snake_case Swift properties and plain
  `Codable`. Reach for MetaCodable only where it removes real work.
- **Releases and betas** are described in `docs/development/releases.md`.
  Triggering one uploads to TestFlight, so only do it when asked.

### Code comment style

- Keep comments concise and close to the code they explain. Explain non-obvious
  intent, constraints, invariants, or failure modes; avoid narrating operations
  that are already clear from names and control flow.
- Describe what the code is and why, not what it replaced. Before-and-after
  belongs in the commit message.
- Document an API's contract in `///` comments: observable behavior, important
  preconditions, return values, and error or cancellation semantics. Keep internal
  implementation rationale beside the relevant code rather than repeating it in
  every protocol, wrapper, and caller.
- Give architectural rationale one authoritative home and reference it where
  needed. Put lengthy design discussions in documentation and change history in
  commits or issues, rather than embedding repeated essays in source files.
- For concurrency and caching, state the precise guarantee and what enforces it
  at the relevant transaction, ownership, or suspension boundary. A short concrete
  race scenario is useful when it explains a guard that would otherwise look
  unnecessary. Distinguish guarantees from assumptions and best-effort behavior.
- Use plain, factual language. Avoid rhetorical explanations, invented terminology,
  and unsupported performance claims; quantify only with evidence and specify
  whether the claim concerns requests, bytes, latency, or computation.
- Update or remove comments when behavior changes. If a function needs a long
  explanation to make its name, Boolean result, or control flow understandable,
  improve the naming or structure first.
