---
name: flightdeck-build
description: Build the working tree as a signed ad-hoc IPA and publish it to a private Flightdeck portal for over-the-air installation (`just flightdeck`). Use when the user asks to send, install, or put a local build or branch on their phone without TestFlight or a cable, or to publish a build to Flightdeck.
---

# Publish an ad-hoc build to Flightdeck

`just flightdeck` runs `scripts/flightdeck.sh`. In order, it:

1. Records the commit and dirty state with `flightdeck provenance`.
2. Archives a Release build with automatic signing into `build/flightdeck/`.
3. Exports the archive ad-hoc with `scripts/ExportOptionsAdHoc.plist`.
4. Publishes the IPA with `flightdeck publish`.

The notes are the branch, the commit subject, and the `changelog.d/` bullets
added since the last TestFlight build (`just beta-notes`).

Flightdeck is a separate private portal and is not part of this repository. Its
own skill or README covers hosting and the portal itself.

## Setup

Machine-specific settings live in `.flightdeck.env` at the repo root. The file is
gitignored; never commit it or copy its values into tracked files.

```sh
FLIGHTDECK_HOME=/path/to/flightdeck   # checkout with .venv/bin/flightdeck
FLIGHTDECK_DEVICES='UDID=Name'        # ';'- or newline-separated
```

The portal URL and token file come from the Flightdeck checkout's
`publisher.env`. Every device must be registered with the team and included in
the ad-hoc profiles; Xcode fetches those via `-allowProvisioningUpdates`.

## Run

```sh
just flightdeck               # build and publish
just flightdeck --no-publish  # archive and export only
```

The script checks the portal's `/healthz` before archiving. The archive takes
several minutes, so run it in the background and report when it finishes. It
prints the publication's build page URL; give the user that link, not a
"latest build" URL.

Notes:

- Uncommitted changes are built. Say so when the tree is dirty, and leave it
  unchanged until the archive finishes.
- The build number is the placeholder in `Config/Shared/Version.xcconfig`, so
  several builds share it. Flightdeck allows this.
- Installing replaces the copy already on the phone, TestFlight included. The
  user accepts that for these builds.
- Report installation only after the user confirms it. A successful publish
  only means the page is up.
- On a signing or validation failure, report the error. Do not bypass
  Flightdeck's checks or change the project's signing settings.
