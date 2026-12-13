#!/usr/bin/env bash
#
# Build the working tree as a signed ad-hoc IPA and publish it to a Flightdeck
# portal for over-the-air installation.
#
#   scripts/flightdeck.sh               # archive -> export -> publish
#   scripts/flightdeck.sh --no-publish  # archive -> export only
#
# Uncommitted changes are included; Flightdeck records the commit and whether
# the tree was dirty. The build number is the placeholder in Version.xcconfig.
#
# Machine-specific settings come from the environment or from the gitignored
# file .flightdeck.env at the repo root (override with SWP_FLIGHTDECK_ENV):
#
#   FLIGHTDECK_HOME     Flightdeck checkout with the CLI in .venv/bin. Its
#                       .flightdeck/publisher.env or publisher.env is sourced
#                       for FLIGHTDECK_URL and FLIGHTDECK_TOKEN_FILE.
#   FLIGHTDECK_DEVICES  Devices to publish for, as UDID=Name entries separated
#                       by newlines or semicolons. Each must be in the ad-hoc
#                       profile.

set -euo pipefail

SCHEME="swift-paperless"
TOOL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="build/flightdeck"
ARCHIVE_PATH="$WORK_DIR/$SCHEME.xcarchive"
EXPORT_DIR="$WORK_DIR/export"
PROVENANCE="$WORK_DIR/source.json"
NOTES="$WORK_DIR/notes.txt"
EXPORT_OPTIONS="$TOOL_ROOT/scripts/ExportOptionsAdHoc.plist"

publish=1
while [ $# -gt 0 ]; do
  case "$1" in
    --no-publish) publish=0 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "error: unknown argument '$1'" >&2; exit 2 ;;
  esac
  shift
done

cd "$TOOL_ROOT"

env_file="${SWP_FLIGHTDECK_ENV:-.flightdeck.env}"
# shellcheck disable=SC1090
[ -f "$env_file" ] && source "$env_file"

: "${FLIGHTDECK_HOME:?set it in .flightdeck.env (see scripts/flightdeck.sh --help)}"
cli="$FLIGHTDECK_HOME/.venv/bin/flightdeck"
[ -x "$cli" ] || { echo "error: no Flightdeck CLI at $cli (run 'uv sync' there)" >&2; exit 1; }

device_args=()
if [ "$publish" -eq 1 ]; then
  for f in "$FLIGHTDECK_HOME/.flightdeck/publisher.env" "$FLIGHTDECK_HOME/publisher.env"; do
    # shellcheck disable=SC1090
    if [ -f "$f" ]; then source "$f"; break; fi
  done
  : "${FLIGHTDECK_URL:?not set by the Flightdeck publisher.env}"
  : "${FLIGHTDECK_TOKEN_FILE:?not set by the Flightdeck publisher.env}"

  while IFS= read -r entry; do
    entry="$(printf '%s' "$entry" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -n "$entry" ] && device_args+=(--device "$entry")
  done < <(printf '%s\n' "${FLIGHTDECK_DEVICES:-}" | tr ';' '\n')
  [ ${#device_args[@]} -gt 0 ] || {
    echo "error: FLIGHTDECK_DEVICES is empty (UDID=Name entries)" >&2
    exit 1
  }

  # Fail on an unreachable portal now rather than after the archive.
  curl --fail --silent --show-error --max-time 15 "$FLIGHTDECK_URL/healthz" >/dev/null
fi

run_xcodebuild() {
  if command -v xcbeautify >/dev/null 2>&1; then
    xcodebuild "$@" | xcbeautify
  else
    xcodebuild "$@"
  fi
}

# Keep DerivedData between runs; a fresh one rebuilds every package.
rm -rf "$ARCHIVE_PATH" "$EXPORT_DIR" "$PROVENANCE" "$NOTES"
mkdir -p "$WORK_DIR"

# Provenance must describe the tree that gets archived, so capture it first and
# leave the tree alone until the archive finishes.
"$cli" provenance --repo "$TOOL_ROOT" --output "$PROVENANCE"

xcodegen generate

resolution_args=()
if [ -f "$SCHEME.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" ]; then
  resolution_args=(-disableAutomaticPackageResolution)
fi

echo "==> Archiving"
run_xcodebuild \
  -project "$SCHEME.xcodeproj" \
  -scheme "$SCHEME" \
  -configuration Release \
  ${resolution_args[@]+"${resolution_args[@]}"} \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE_PATH" \
  -derivedDataPath "$WORK_DIR/DerivedData" \
  -skipPackagePluginValidation -skipMacroValidation \
  -allowProvisioningUpdates \
  archive

echo "==> Exporting ad-hoc IPA"
run_xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -allowProvisioningUpdates

ipa="$(find "$EXPORT_DIR" -maxdepth 1 -name '*.ipa' | head -1)"
[ -n "$ipa" ] || { echo "error: no .ipa produced in $EXPORT_DIR" >&2; exit 1; }
echo "Exported: $ipa"

if [ "$publish" -eq 0 ]; then
  exit 0
fi

# The portal shows the commit and dirty state itself; the notes add the branch,
# the commit subject, and the changelog bullets since the last TestFlight build.
{
  branch="$(git rev-parse --abbrev-ref HEAD)"
  echo "$branch: $(git log -1 --format=%s)"
  delta="$(uv run --quiet --project scripts scripts/changelog.py delta HEAD)"
  if [ -n "$delta" ]; then
    printf '\n%s\n' "$delta"
  fi
} > "$NOTES"

echo "==> Publishing to Flightdeck"
"$cli" publish "$ipa" \
  --provenance "$PROVENANCE" \
  "${device_args[@]}" \
  --name "Swift Paperless" \
  --notes "$NOTES" \
  --token-file "$FLIGHTDECK_TOKEN_FILE"
