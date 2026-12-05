---
name: apple-xcstrings
description: Queries and edits Apple String Catalog (.xcstrings) JSON files using the project’s xcstrings_tool.py script. Preserves existing key order, indentation, colon spacing, and trailing file bytes when adding keys. Use when working with .xcstrings, Localizable.xcstrings, localization keys, String Catalog, translator comments, or Crowdin string export in this repo.
---

# Apple String Catalog (xcstrings) — Swift Paperless

## What these files are

- **Format**: JSON String Catalog (`.xcstrings`) with top-level `sourceLanguage`, a `strings` object of entries, and usually `version` (`"1.0"`).
- **Typical entry**: optional `comment`, `extractionState` (`manual`), `localizations` → locale code → `stringUnit` → `state` + `value`. Plural and other **variations** exist in catalogs (see `App.xcstrings`); the bundled tool only **adds** simple `stringUnit` entries.
- **Repo layout**: the UI catalogs live under `AppShared/Sources/AppShared/Resources/Localization/` (e.g. `App.xcstrings`, `Settings.xcstrings`, …). Other catalogs are in `swift-paperless/Localization/` (App Intents), `ShareExtension/mul.lproj/`, and `store/screenshots/`.
- **Swift usage**: strings are referenced via generated accessors, one per catalog, such as `.app(...)` and `.settings(...)` (see `AGENTS.md` and `docs/development/localization.md`).

## Tool (required for edits)

Run the reusable script (repo root as cwd):

```bash
python3 .agents/skills/apple-xcstrings/scripts/xcstrings_tool.py --help
```

### Query (read-only)

Safe on any valid catalog; uses `json` load only.

```bash
python3 .agents/skills/apple-xcstrings/scripts/xcstrings_tool.py query PATH list-keys
python3 .agents/skills/apple-xcstrings/scripts/xcstrings_tool.py query PATH get KEY
python3 .agents/skills/apple-xcstrings/scripts/xcstrings_tool.py query PATH has KEY   # exit 1 if missing
python3 .agents/skills/apple-xcstrings/scripts/xcstrings_tool.py query PATH meta
```

### Add a simple string entry

Insertion is **surgical**: existing file bytes outside the new block are left unchanged (key order among existing keys, indentation, spaces around `:`, odd blank lines inside unrelated entries, and trailing whitespace after the root `}` are preserved).

```bash
python3 .agents/skills/apple-xcstrings/scripts/xcstrings_tool.py add PATH NEW_KEY --en "English" \
  [--comment "Translator note"] \
  [--after EXISTING_KEY | --before EXISTING_KEY] \
  [--copy-locales-from EXISTING_KEY | --locale da=… --locale de=…] \
  [--dry-run]
```

- **Placement**: default is **case-insensitive alphabetical** among `strings` keys (same idea as ordering in Xcode). Use **`--after`** / **`--before`** for explicit neighbors.
- **Locales**: default is English-only (`en`). **`--copy-locales-from KEY`** copies locale *codes* from another entry and fills each with the `--en` value (typical placeholder until Crowdin translates). **`--locale loc=value`** sets an explicit set (repeat flag); do not combine with `--copy-locales-from`.
- **`--dry-run`**: prints the full file to stdout; omit to write the path in place.

After adding a key, wire up Swift using the same patterns as neighboring strings. The accessors are generated at build time. Give every key a `--comment`; `docs/development/localization.md` says what it should contain.

### Internal check

```bash
python3 .agents/skills/apple-xcstrings/scripts/xcstrings_tool.py roundtrip PATH
```

Confirms the script’s full pretty-printer matches the file byte-for-byte. Some files (e.g. extra blank lines *inside* a value object) may **not** round-trip; that is expected—**prefer `add`**, which does not rely on full-file rewrite.

## Agent rules

- **Do not** hand-edit large JSON for mechanical key insertion; use **`add`** so formatting stays stable.
- **Do not** regenerate an entire catalog with generic `json.dump` in automation; it will reorder keys and break style.
- For **plural / variations / substitutions**, use Xcode or extend the catalog manually following existing entries; do not pretend the `add` command supports those shapes yet.
