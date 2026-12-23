#!/usr/bin/env python3
"""Decide which jobs and package tests a Build workflow run needs.

Reads the names of the paths-filter filters that matched from APP_CHANGES and
TOOL_CHANGES (JSON lists) and writes the decision as step outputs. An empty or
unset variable means the run has no change list (a scheduled or manual run),
and everything counts as changed.
"""

import json
import os
import sys

# Each local package with the local packages it depends on, as declared in its
# Package.swift, in test order: every package after its dependencies.
PACKAGE_DEPENDENCIES: dict[str, list[str]] = {
    "Common": [],
    "DataModel": ["Common"],
    "Networking": ["Common", "DataModel"],
    "Persistence": ["Common", "DataModel"],
    "Scanning": [],
    "AppShared": ["Common", "DataModel", "Networking", "Persistence"],
}

# The filter that matches changes to the toolchain or the workflow, which affect
# every package's tests.
TOOLCHAIN = "toolchain"


def decide(changes: set[str] | None, draft: bool) -> dict[str, str]:
    """Return the step outputs for the given matched filters.

    A package's filter is its name in lower case. `changes` is None when the
    run has no change list.
    """

    def changed(name: str) -> bool:
        return changes is None or name in changes

    packages = [
        package
        for package, dependencies in PACKAGE_DEPENDENCIES.items()
        if changed(TOOLCHAIN)
        or any(changed(p.lower()) for p in [package, *dependencies])
    ]
    app = changed("app")
    # Drafts skip the macOS job; marking one ready for review runs it.
    macos = not draft and (app or bool(packages))
    scripts = changed("scripts")
    telemetry = changed("telemetry")

    skips = [
        job
        for job, needed in [
            ("macos", macos),
            ("release-tools", scripts),
            ("telemetry-collector", telemetry),
        ]
        if not needed
    ]

    def flag(value: bool) -> str:
        return "true" if value else "false"

    return {
        "app": flag(app),
        "macos": flag(macos),
        "packages": json.dumps(packages, separators=(",", ":")),
        "scripts": flag(scripts),
        "telemetry": flag(telemetry),
        "skips": ",".join(skips),
    }


def parse_changes(*values: str | None) -> set[str] | None:
    """Union the JSON lists of matched filters; None if any is missing."""
    changes: set[str] = set()
    for value in values:
        if not value:
            return None
        changes.update(json.loads(value))
    return changes


def main() -> None:
    changes = parse_changes(
        os.environ.get("APP_CHANGES"), os.environ.get("TOOL_CHANGES")
    )
    outputs = decide(changes, draft=os.environ.get("DRAFT") == "true")
    lines = "".join(f"{key}={value}\n" for key, value in outputs.items())
    sys.stdout.write(lines)
    if path := os.environ.get("GITHUB_OUTPUT"):
        with open(path, "a") as f:
            f.write(lines)


if __name__ == "__main__":
    main()
