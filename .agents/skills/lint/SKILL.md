---
name: lint
description: Runs the project's linter suite. Use when the user asks to run linters, lint the code, check code style, or fix formatting.
---

# Run Linters

## Quick Start

Run the full lint suite:

```bash
just lint
```

This runs three checks in sequence:
1. **lint-format** – `swift-format` on all Swift files (formats in-place)
2. **lint-whitespace** – `.ci/lint.py whitespace` (trailing whitespace, etc.)
3. **lint-eof** – `.ci/lint.py eof` (ensures newline at EOF)

## Individual Steps

To run a single check:

```bash
just lint-format    # Swift formatting only
just lint-whitespace
just lint-eof
```

The same checks, plus Python and workflow linters, run as pre-commit hooks
(`.pre-commit-config.yaml`).

`just lint-strings` lists localization keys that no Swift code references. It is
not part of `just lint`.

## When to Use

- User asks to "run linters", "lint", "check code style", or "fix formatting"
- Before committing changes
- After making edits that may affect formatting
