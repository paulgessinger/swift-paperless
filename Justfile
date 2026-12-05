default_port := '5006'

zensical := "uv run --with-requirements docs/requirements.txt zensical"

docs-serve port=default_port:
  {{zensical}} serve -o -a localhost:{{port}}

# Download the telemetry dashboard's vendored JavaScript, verified against pinned hashes.
telemetry-vendor:
  python3 -I telemetry-collector/scripts/fetch_vendor.py

# Expects the `dokku` and `dokku-dashboard` remotes from telemetry-collector/README.md.
# Force-pushes, since the Dokku remotes only hold deploys; --no-verify skips the LFS hook.

# Deploy the collector and the dashboard from a local branch.
telemetry-deploy ref="telemetry-collector":
  git push --no-verify --force dokku "refs/heads/{{ref}}:refs/heads/main"
  git push --no-verify --force dokku-dashboard "refs/heads/{{ref}}:refs/heads/main"

docs:
  {{zensical}} build
  rm -f site/requirements.in site/requirements.txt
  mkdir -p site/release_notes/md
  cp docs/release_notes/*.md site/release_notes/md
  uv run scripts/whats_new.py build docs/release_notes site/whats_new

# Rebuild docs/whats_new (gitignored) on every release note change.
whats-new-watch:
  uv run scripts/whats_new.py watch docs/release_notes docs/whats_new

# Serve the docs with live decks, for the "Generated" What's New preview.
whats-new-serve port=default_port:
  #!/usr/bin/env bash
  set -euo pipefail
  uv run scripts/whats_new.py watch docs/release_notes docs/whats_new &
  trap 'kill $!' EXIT
  {{zensical}} serve -a localhost:{{port}}

version_xcconfig := 'Config/Shared/Version.xcconfig'

# Generate swift-paperless.xcodeproj from project.yml (it is gitignored).
alias g := generate
generate:
  xcodegen generate

alias o := open
open: generate
  open swift-paperless.xcodeproj


alias sv := set_version
set_version version:
  uv run bump.py version {{version_xcconfig}} {{version}}

alias sb := set_build
set_build number:
  uv run bump.py build {{version_xcconfig}} {{number}}

# Anchored at the line start so the comments naming these settings are skipped.
get-version:
  @grep -m1 '^MARKETING_VERSION' {{version_xcconfig}} | sed 's/.*= //'

get-build:
  @grep -m1 '^CURRENT_PROJECT_VERSION' {{version_xcconfig}} | sed 's/.*= //'

# Needs `asc` logged in; counts in-flight uploads too. The number in
# Version.xcconfig is only a placeholder; e.g. `just set_build $(just next-build)`.
# Print the next free TestFlight build number from App Store Connect.
next-build:
  @scripts/next_build_number.sh

# Build, sign, and upload to TestFlight through CI, then tag the uploaded build.
# Example: just release --ref release/v1.10 --dry-run
# Tooling runs from main; --ref selects application source (defaults to main).
alias beta := release
[positional-arguments]
release *args:
  python3 scripts/release_dispatch.py "$@"

# Offline tests for workflow dispatch and source/tooling separation.
release-test:
  uv run --no-project --with pytest==8.4.2 python -m pytest scripts/tests/test_release.py

# The build+sign+upload half of `just beta`, as run by CI. Locally useful for
# `just beta-ci --no-upload` (archive+export only) or `just beta-ci --dry-run`
# (adds `asc builds upload --dry-run`). Neither uploads or tags anything.
beta-ci *args:
  scripts/beta_ci.sh {{args}}

# The notes the next beta from `ref` would publish (bullets added to
# changelog.d/ since the last build tag).
beta-notes ref='HEAD':
  scripts/changelog.py delta {{ref}}

# Regenerate changelog.txt — the offline copy of the per-build TestFlight notes —
# from the build prereleases on GitHub.
changelog-archive:
  scripts/changelog.py archive

# Trigger the one-off GitHub workflow that imports translations already stored
# in the multilingual String Catalogs. Crowdin credentials stay in GitHub.
crowdin-push-translations:
  gh workflow run crowdin-upload-translations.yml

# Attach/fix TestFlight "What to Test" notes on an existing build (no rebuild).
# Sends what the beta flow would have sent for the checked-out commit (emoji
# stripped) as the whatsNew for the given build. Override `version` (default:
# Version.xcconfig) and/or give a `notes` file to replace the body. Needs asc
# logged in or APP_STORE_CONNECT_*.
set-test-notes build version='' notes='':
  scripts/set_test_notes.sh {{build}} {{version}} {{notes}}

# Creates the App Store version if needed. Needs `asc` logged in or
# APP_STORE_CONNECT_*.
# Upload metadata, framed screenshots and app previews (no IPA). Replaces them on ASC.
deliver *args:
  uv run --project scripts swpngx deliver --version "$(just get-version)" {{args}}

# Metadata only (release notes, description, …) — no screenshots.
deliver-metadata:
  just deliver --skip-screenshots

# Dry run for `just deliver`.
deliver-preview:
  just deliver --dry-run

# Offline tests for `just deliver`.
deliver-test:
  uv run --project scripts --with pytest==8.4.2 python -m pytest scripts/tests/test_deliver.py

default_os := '27.0'
default_device := 'iPhone 18 Pro'
build os=default_os device=default_device: generate
  #!/usr/bin/env bash
  xcodebuild -scheme swift-paperless -project ./swift-paperless.xcodeproj -configuration Release -destination "platform=iOS Simulator,OS={{os}},name={{device}}" | xcbeautify

_test_swift package:
  swift test --package-path {{package}}

# Host-runnable package tests (Common, DataModel, Networking, Persistence,
# AppShared, Scanning) run natively on macOS via `swift test`. AppViews is
# iOS-only and has no test target of its own.
test: (_test_swift "Common") (_test_swift "DataModel") (_test_swift "Networking") (_test_swift "Persistence") (_test_swift "AppShared") (_test_swift "Scanning")

lint-format:
  find . -name '*.swift' \
    -not -path '*/.git/*' -not -path '*/.build/*' -not -path "*/.agents/*" \
    | parallel swift-format format --in-place {}

lint-whitespace:
  uv run .ci/lint.py whitespace

lint-eof:
  uv run .ci/lint.py eof

# List localization keys no Swift code uses; pass --remove to delete them
lint-strings *args:
  uv run .ci/unused_strings.py {{args}}

lint: lint-format lint-whitespace lint-eof

resolve-packages: generate
  xcodebuild -project swift-paperless.xcodeproj \
    -scheme swift-paperless \
    -resolvePackageDependencies | xcbeautify

demo-up:
  uv run --project scripts swpngx capture setup

demo-down:
  uv run --project scripts swpngx capture teardown

# Fresh demo backend holding only the fixture documents (wipes its data).
demo-reset:
  uv run --project scripts swpngx capture setup --recreate

# Needs `just demo-up`; frames into store/screenshots/framed for `just deliver`.
# Capture and frame App Store screenshots for every locale (--skip-build reuses the last build).
# Stops for the iPhone Duo poses; `--device <id>` captures one device.
screenshots *args:
  uv run --project scripts swpngx capture capture {{args}}
  uv run --project scripts swpngx promo screenshots

# Render the localized "Paper to pixels" app preview from the iPhone captures.
previews *args:
  uv run --project scripts swpngx promo previews {{args}}

# Review the framed screenshots and the metadata in the browser.
screenshots-preview:
  uv run --project scripts swpngx preview
