#!/usr/bin/env bash
# Generate build/PackageTests.xcodeproj, whose PackageTests scheme builds and
# runs the tests of the given local packages in one xcodebuild invocation.
#
# Usage: .ci/package-tests-project.sh DataModel Networking ...
#
# Each package's test target is <Package>Tests. The scheme lists only the given
# packages because xcodebuild builds every testable in a scheme, even with
# -only-testing.
#
# The project gets the app's Package.resolved, so with
# -disableAutomaticPackageResolution the tests use the app's pinned versions.
# That lockfile pins every remote dependency of the packages except Common's
# macro-test dependencies, so Common's tests run separately with `swift test`.
set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: $0 PACKAGE..." >&2
  exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/build"
mkdir -p "$out"

{
  echo "name: PackageTests"
  echo "packages:"
  for package in "$@"; do
    echo "  $package: {path: ../$package}"
  done
  # xcodebuild needs a build target in the scheme; package test targets only
  # count as testables.
  echo "aggregateTargets:"
  echo "  PackageTestsBuild:"
  echo "    targets: []"
  echo "schemes:"
  echo "  PackageTests:"
  echo "    build:"
  echo "      targets:"
  echo "        PackageTestsBuild: all"
  echo "    test:"
  echo "      targets:"
  for package in "$@"; do
    echo "        - package: $package/${package}Tests"
  done
} > "$out/PackageTests.yml"

xcodegen generate --quiet --spec "$out/PackageTests.yml" --project "$out"

resolved="xcshareddata/swiftpm/Package.resolved"
mkdir -p "$out/PackageTests.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
cp "$root/swift-paperless.xcodeproj/project.xcworkspace/$resolved" \
  "$out/PackageTests.xcodeproj/project.xcworkspace/$resolved"
