---
name: sync-release-notes
description: Synchronize app release notes between docs release note files and the GitHub release body for a specific tag/version. Use when the user asks to align, reconcile, diff, or sync release notes after editing either the docs release note file or the GitHub release text.
---

# Sync Release Notes

Use this skill when release notes may have diverged between docs and GitHub.

## Inputs to Confirm

Collect these values first:
- `version` (example: `1.9.1`)
- `tag` (example: `v1.9.1`; default `v<version>`)

If possible, infer `version` from local git diff first (see "Source-of-Truth Heuristic"). If inference is ambiguous, ask the user to confirm.

## Files and Sources

- Docs source path: `docs/release_notes/v<version>.md`
- GitHub source: release body for tag `v<version>`

Treat neither source as canonical by default. In high-confidence cases, auto-select the likely source and minimize prompts.

## Source-of-Truth Heuristic

Before asking the user for canonical wording, inspect local git diff and recent git history:
- If `docs/release_notes/v<version>.md` is modified locally (staged or in working tree), treat docs as the likely new source of truth.
- If exactly one `docs/release_notes/v*.md` file is modified, infer `version` from that path.
- If no docs release-note file is modified, inspect recent commits for release-note edits to the same version.
- If recent commits include `docs/release_notes/v<version>.md`, treat docs as a stronger candidate.
- If no docs release-note signal is found in diff or recent history, confidence is low.

Confidence rules:
- **High confidence**: one modified `docs/release_notes/v*.md` file matching one version, or strong recent-history match for a single version.
- **Medium confidence**: weak or mixed signals from recent-history checks.
- **Low confidence**: no release-note docs signal, multiple modified versions, or conflicting signals.

Behavior:
- High confidence: auto-select docs as canonical, generate aligned variants, and ask only one final confirmation right before any GitHub write.
- Medium confidence: propose a likely source and explicitly mention uncertainty.
- Low confidence: ask the user which source to use (docs, GitHub, or merge).

## Workflow

Copy this checklist and keep it updated during execution:

```text
Sync Progress
- [ ] Detect likely source/version from git diff
- [ ] Check recent git history for release-note edits
- [ ] Confirm version/tag
- [ ] Read docs release note file
- [ ] Read GitHub release body for same tag
- [ ] Normalize content for comparison
- [ ] Show meaningful differences
- [ ] Select canonical source (auto on high confidence; ask on low confidence)
- [ ] Produce aligned docs variant
- [ ] Produce aligned GitHub variant
- [ ] Ask one final confirmation before GitHub write
- [ ] Verify both outputs are aligned
```

### 1) Read Current Content

- Inspect git diff first to detect modified release-note docs files.
- Check recent git history for release-note edits related to this version.
- Read `docs/release_notes/v<version>.md` from the repo.
- Read the GitHub release notes body for `tag`.
- If the release does not exist yet, treat GitHub source as empty and ask user whether to create it.

Suggested commands:

```bash
git diff --name-only
git log --name-only --pretty=format: -n 30 -- docs/release_notes
gh release view v1.9.1 --json tagName,body,url
```

If `gh release view` fails because tag/release is missing, report clearly and continue with user direction.

### 2) Normalize Before Diff

Normalize for comparison only:
- Trim trailing whitespace.
- Normalize line endings.
- Ignore docs top heading `# v<version>` when comparing with GitHub body.
- Ignore the docs file's YAML front matter (the `---` block at the top). It
  holds the app's What's New deck, not release notes, and never appears in the
  GitHub body.

Do not silently rewrite user wording while normalizing.

### 3) Manual Diff Required

- Present a concise diff summary (sections/bullets added, removed, or reworded).
- If source-of-truth confidence is high, do not ask per-diff or per-source questions; proceed with the likely source.
- If confidence is low, ask explicit confirmation before selecting final wording.
- If the user asks to merge both, preserve all user-facing items without inventing changes.

### 4) Generate Both Variants

After user confirmation, create both outputs:

- **Docs variant** (`docs/release_notes/v<version>.md`)
  - Keep any existing YAML front matter unchanged at the top
  - Must include top heading: `# v<version>`
  - Keep the agreed section/bullet content

- **GitHub variant** (release body)
  - Same section/bullet content as docs
  - Omit the front matter and the top heading `# v<version>`

Equivalent content means same user-facing sections and bullets, excluding the docs heading rule above.

### 5) Apply Updates Safely

- If docs differs from final content, update the file.
- If GitHub differs from final content, update the release body.
- In high-confidence flow, ask a single final confirmation right before GitHub write.
- In low-confidence flow, resolve source choice first, then still ask final GitHub-write confirmation.

Suggested command for applying GitHub body:

```bash
gh release edit v1.9.1 --notes-file <tmp>/v1.9.1-github-notes.md
```

## Output Rules

- Keep language user-facing and concise.
- Do not invent features or fixes.
- Preserve existing section style unless user requests reformatting.
- Report what changed in each target:
  - docs file path
  - GitHub release tag
  - whether each side changed or was already aligned
  - release URL (if available)
