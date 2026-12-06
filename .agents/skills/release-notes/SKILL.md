---
name: release-notes
description: Creates app release notes from changelog.txt with a git-history audit, writes docs/release_notes/vX.Y.Z.md on main, and prepares a draft GitHub release plus tag content. Use only when the user explicitly asks to prepare a release, release notes, App Store release notes, tag, or GitHub release.
---

# Release Notes

Use this skill for the project's manual release workflow.

## Inputs to Confirm

Collect these values first:
- `version` (example: `1.8.0`)
- `build` (example: `181`, optional if unknown)
- `release_branch` (`main` or exact `release/vX.Y` branch name)
- `release_scope` (`minor release` or `patch release`)
- `history_range` (for example: previous tag to `HEAD`, or a specific commit range)
- `tag` (default: `v<version>`)
- `release_mode` (`draft` by default, `publish` only when explicitly requested)

If anything is missing, ask before writing files or creating tags/releases.

## Source of Truth

- Primary release source: the entries for this version in `changelog.txt`, the
  offline copy of the per-build TestFlight notes. Refresh it first with
  `just changelog-archive`; it is rebuilt from the `builds/<version>/<build>`
  prereleases on GitHub.
- `changelog.d/` on the release branch holds the same bullets plus any that no
  build has published yet. Read it with `scripts/changelog.py current <ref>`.
- Published docs page file: `docs/release_notes/v<version>.md` on `main` (required for website deployment)
- Release commit source: selected `release_branch` (`main` or exact `release/vX.Y`)

## Workflow

Copy this checklist and keep it updated during execution:

```text
Release Progress
- [ ] Confirm release inputs
- [ ] Refresh and read changelog.txt, then check changelog.d for unpublished bullets
- [ ] Audit git history on the target release branch
- [ ] Draft release notes markdown
- [ ] Create/update docs/release_notes/v<version>.md on main
- [ ] Draft the What's New deck front matter (if the user wants one)
- [ ] Commit and push docs release note on main
- [ ] Verify markdown content with user
- [ ] Create git tag
- [ ] Create or update GitHub draft release
```

### 1) Draft Release Notes

- Start from the user-facing bullets for the target version in `changelog.txt`,
  across all of its builds.
- Add any bullet in `changelog.d/` that no build has published yet.
- Cross-check against the git history audit before finalizing notes.
- Preserve concise, user-facing language.
- Group into stable sections when possible:
  - `New`
  - `Improvements`
  - `Fixes`
- If a section is empty, omit it.
- Do not invent features.

Use [release_notes_template.md](release_notes_template.md) as the base.

### 2) Audit Git History

- Inspect commit history for the selected `release_branch` (`main` or `release/vX.Y`) over `history_range`.
- Purpose: catch user-facing changes missing from `changelog.txt`.
- Review commits, PR titles, and merge commits for release-relevant items.
- If history and changelog disagree, ask the user before adding or removing bullets.
- Default history range should be from the previous stable app tag (`v*`) to `release_branch` `HEAD`.
- Do not use `builds/*` tags as the default anchor for user-facing release notes.

### 3) Write Docs Release Note

- Always create `docs/release_notes/v<version>.md` on `main` so docs deploy to the website.
- If release work is happening from `release/vX.Y`, still write this docs file on `main`.
- Ensure this file content is the canonical markdown for release publishing.
- Verify the file exists on `main` before using it for release tooling.
- Commit the docs file on `main` (release-notes-only commit is fine).
- Push `main` so the docs page can deploy before or alongside the GitHub release.

### 3a) What's New Deck (Optional)

The app's paged What's New screen comes from a `whats_new` key in the YAML
front matter of `docs/release_notes/v<version>.md`; the docs build publishes it
as `whats_new/<version>.json`, and the app falls back to these release notes
when a version has none. The format is documented under "What's New decks" in
the README's maintenance section.

- Ask whether this release gets a deck; a patch release usually doesn't.
- Draft it from the notes' headline items: a short title and one-line `text`
  per card, an SF Symbol `icon`, and optionally the fuller prose as `detail`.
  Duplicating wording from the notes is fine.
- Check it before committing:
  `uv run scripts/whats_new.py build docs/release_notes site/whats_new`
- Show the drafted deck to the user alongside the notes.

### 4) Tag + GitHub Release

- Keep content aligned with docs release notes, but format for GitHub:
  - `docs/release_notes/v<version>.md` keeps the top heading `# v<version>`
  - GitHub release notes must omit that top version heading
  - GitHub release notes must also omit the YAML front matter (the `---` block
    at the top), which only feeds the What's New deck
  - Keep section structure and bullets otherwise equivalent
- Preferred flow:
  1. Ensure docs release note commit is pushed on `main`
  2. Ensure `release_branch` commit is identified (this is the tag target)
  3. Create tag `v<version>` on that release commit
  4. Push the tag
  5. Create or update GitHub release in `draft` mode unless user asked to publish
  6. Use release body without the front matter and the top `# v<version>` heading

Example commands:

```bash
git tag v1.8.0 <release-commit>
git push origin v1.8.0
gh release create v1.8.0 --draft --title "v1.8.0" --notes-file <tmp>/v1.8.0-github-notes.md --verify-tag
```

Only run tag/release commands when explicitly requested.

Notes:
- Draft release URLs may use an `untagged-*` slug even when the release `tagName` is set correctly.
- If a release already exists, use `gh release edit` instead of failing.

## Output Rules

- Keep release notes user-facing and concise.
- Match wording across docs, tag/release notes, and any shared content.
- Docs page includes `# v<version>`; GitHub release notes body should not repeat that heading.
- Front matter stays in the docs page only, never in the GitHub release body.
- When done, report:
  - created file path
  - tag name
  - release mode (`draft` or `published`)
  - GitHub release URL (if created/updated)
