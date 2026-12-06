---
name: beta
description: Cut a TestFlight beta by dispatching the GitHub Actions beta workflow (`just beta`). Use when the user asks to cut or ship a beta, push a build to TestFlight, trigger the beta workflow, or check on a beta run that is in flight.
---

# Cut a TestFlight Beta

`just beta` (an alias of `just release`) builds nothing locally. It dispatches
`.github/workflows/beta.yml` for a ref that is **already on GitHub**. CI asks
App Store Connect for the build number, builds, signs, uploads, and only then
records what shipped as the `builds/<version>/<build>` tag and its prerelease.
`docs/development/releases.md` describes the flow in full.

Consequences: uncommitted or unpushed local work is **not** in the build, and a
successful run publishes to TestFlight. That is outward-facing and cannot be
undone, so always confirm with the user before triggering (step 3).

Requires `gh` authenticated against the repository.

## Steps

### 1. Pick the ref

The default and usual case is `main`. The user may name a release branch
(`release/v1.12`), a tag, or a commit. It must exist on GitHub.

### 2. Preview what would ship

```bash
git fetch --quiet origin <ref> --tags
just beta-notes origin/<ref>
git show origin/<ref>:Config/Shared/Version.xcconfig | grep -m1 '^MARKETING_VERSION'
```

`beta-notes` prints the bullets `changelog.d/` gained since the last build tag,
which become the build's release notes. It reads them from git at that ref, so
the checked-out branch does not matter. Empty output means the build ships
without notes; say so rather than glossing over it.

CI computes the notes with the tooling on `main`. If the current checkout
changes `scripts/changelog.py`, the preview may differ from what CI publishes.

The build number is not chosen here: App Store Connect assigns the next one.

### 3. Confirm with the user

Without a terminal the dispatcher refuses to run unless it gets `--yes`, so the
confirmation has to happen in the conversation. Show the ref, version, and
notes from step 2 and get an explicit go-ahead first.

If the request already said to go ahead, still show the preview, then trigger.

### 4. Trigger

```bash
just beta --ref <ref> --yes
```

Other flags:

- `--build-number N` - re-run a failed upload at a known number.
- `--dry-run` - CI builds and exports but does not tag or publish. It still
  calls `asc builds upload --dry-run`, which **reserves a build number** in App
  Store Connect. For a smoke test that uses none, run `just beta-ci --no-upload`
  locally instead.

### 5. Report the run

```bash
gh run list --workflow beta.yml --limit 1 --json databaseId,url,status
```

Give the user the run URL. The job takes up to about 45 minutes, so do not
block on `gh run watch`; check back at long intervals if the user wants to know
when it lands.

## When it fails

- **Upload fails**: no tag is created, so nothing is half-recorded. Re-run with
  `--build-number N` at the number the failed run tried, if that number was
  already consumed.
- **Notes look wrong**: fix the files in `changelog.d/` on the ref, push, and
  preview again. To change notes that are already published, edit the
  `builds/<version>/<build>` release body on GitHub and run
  `just set-test-notes <build>` for the TestFlight text.
