#!/usr/bin/env python3
"""
Read and modify Apple String Catalog (.xcstrings) files while preserving:
- key ordering (OrderedDict),
- indentation (2 spaces, detected from file),
- colon spacing (\": \" vs \" : \", detected from file),
- trailing bytes after the root closing brace (typically final newline(s)).

Requires Python 3.9+ (uses generic list[] types; adjust if needed for 3.8).
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from collections import OrderedDict
from pathlib import Path
from typing import Any, Mapping, Sequence


def _detect_colon_space(sample: str) -> bool:
    """True if keys use the Xcode style with spaces around colons (\"key\" : value)."""
    # Prefer a pattern that only matches JSON keys, not URLs in string values.
    return bool(re.search(r'^\s*"[^"]+"\s+:\s*', sample, re.MULTILINE))


def _detect_indent(sample: str) -> str:
    m = re.search(r"\n( +)\"", sample)
    if m:
        return m.group(1)
    return "  "


def _split_root_json_and_trailer(text: str) -> tuple[str, str]:
    """
    Separate the JSON document from trailing bytes after the root '}'.
    Trailing content must be whitespace-only (otherwise the file is rejected).
    """
    idx = text.rfind("}")
    if idx < 0:
        raise ValueError("No closing brace found in file")
    trailer = text[idx + 1 :]
    if trailer.strip():
        raise ValueError("Non-whitespace content after root closing brace")
    body = text[: idx + 1]
    return body, trailer


def loads_ordered(text: str) -> tuple[OrderedDict[str, Any], str]:
    body, trailer = _split_root_json_and_trailer(text)
    data = json.loads(body, object_pairs_hook=OrderedDict)
    if not isinstance(data, OrderedDict):
        raise TypeError("Expected object at JSON root")
    return data, trailer


def _emit_scalar(o: Any) -> str:
    return json.dumps(o, ensure_ascii=False)


def emit_pretty(
    o: Any,
    *,
    indent: str,
    colon_space: bool,
    depth: int = 0,
) -> str:
    """Emit JSON with stable ordering and repo-consistent spacing."""
    pad = indent * depth
    child_pad = indent * (depth + 1)

    sep = " : " if colon_space else ": "

    if isinstance(o, Mapping):
        if not o:
            # Xcode String Catalog uses a blank line inside an otherwise empty object.
            close_pad = indent * depth
            return f"{{\n\n{close_pad}}}"
        lines = ["{"]
        items = list(o.items())
        for i, (k, v) in enumerate(items):
            key_txt = json.dumps(k, ensure_ascii=False) + sep
            v_str = emit_pretty(
                v, indent=indent, colon_space=colon_space, depth=depth + 1
            )
            if isinstance(v, (Mapping, Sequence)) and not isinstance(v, (str, bytes)):
                # Multiline value
                lines.append(f"{child_pad}{key_txt}{v_str}")
            else:
                lines.append(f"{child_pad}{key_txt}{v_str}")
            if i < len(items) - 1:
                lines[-1] += ","
        lines.append(f"{pad}}}")
        return "\n".join(lines)

    if isinstance(o, Sequence) and not isinstance(o, (str, bytes)):
        if not o:
            return "[]"
        lines = ["["]
        for i, item in enumerate(o):
            item_str = emit_pretty(
                item, indent=indent, colon_space=colon_space, depth=depth + 1
            )
            if isinstance(item, (Mapping, Sequence)) and not isinstance(
                item, (str, bytes)
            ):
                lines.append(f"{child_pad}{item_str}")
            else:
                lines.append(f"{child_pad}{item_str}")
            if i < len(o) - 1:
                lines[-1] += ","
        lines.append(f"{pad}]")
        return "\n".join(lines)

    return _emit_scalar(o)


def format_catalog(
    data: OrderedDict[str, Any],
    *,
    indent: str,
    colon_space: bool,
    trailer: str,
) -> str:
    body = emit_pretty(data, indent=indent, colon_space=colon_space, depth=0)
    return body + trailer


def _infer_style(text: str) -> tuple[str, bool]:
    sample = text[:8000]
    return _detect_indent(sample), _detect_colon_space(sample)


def _skip_json_string(s: str, i: int) -> int:
    """Advance past a JSON string starting at index i (must point at opening quote)."""
    if i >= len(s) or s[i] != '"':
        raise ValueError("expected string at position")
    i += 1
    while i < len(s):
        c = s[i]
        if c == "\\":
            i += 2
            continue
        if c == '"':
            return i + 1
        i += 1
    raise ValueError("unterminated JSON string")


def match_brace_object(s: str, open_brace_idx: int) -> int:
    """
    Given index of '{', return index immediately after the matching '}'.
    Skips braces and brackets inside JSON strings.
    """
    if open_brace_idx >= len(s) or s[open_brace_idx] != "{":
        raise ValueError("expected '{'")
    depth = 1
    i = open_brace_idx + 1
    n = len(s)
    while i < n and depth:
        c = s[i]
        if c == '"':
            i = _skip_json_string(s, i)
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
        i += 1
    if depth != 0:
        raise ValueError("unbalanced braces in JSON")
    return i


def find_strings_object_inner_span(text: str) -> tuple[int, int]:
    """
    Return (inner_lo, inner_hi) with inner_hi exclusive, for the slice inside the strings
    object's braces: text[inner_lo:inner_hi] lies between '{' and the closing '}'.
    """
    m = re.search(r'"strings"\s*:\s*\{', text)
    if not m:
        raise ValueError('Catalog has no "strings" object')
    brace_open = m.end() - 1
    brace_close = match_brace_object(text, brace_open)
    return brace_open + 1, brace_close


def find_key_entry_span(
    text: str, key: str, inner_lo: int, inner_hi: int
) -> tuple[int, int] | None:
    """
    Find [line_start, end) covering one strings entry: from the indent before the key
    through the value object and an optional trailing comma (Xcode pretty-print style).
    """
    needle = json.dumps(key, ensure_ascii=False)
    pat = re.compile(r"(?m)^(\s*)" + re.escape(needle) + r"\s*:")
    m = pat.search(text, inner_lo, inner_hi)
    if not m:
        return None
    line_start = m.start()
    i = m.end()
    while i < len(text) and text[i] in " \t\n\r":
        i += 1
    if i >= len(text) or text[i] != "{":
        raise ValueError(f"Malformed catalog near key {key!r}")
    end = match_brace_object(text, i)
    while end < len(text) and text[end] in " \t":
        end += 1
    if end < len(text) and text[end] == ",":
        end += 1
    return line_start, end


def emit_strings_entry_fragment(
    key: str,
    entry: Mapping[str, Any],
    *,
    indent: str,
    colon_space: bool,
    trailing_comma: bool,
) -> str:
    """One top-level entry inside \"strings\" (4-space indent in this repo's catalogs)."""
    sep = " : " if colon_space else ": "
    child_pad = indent * 2
    inner = emit_pretty(
        OrderedDict(entry.items()), indent=indent, colon_space=colon_space, depth=2
    )
    body = f"{child_pad}{json.dumps(key, ensure_ascii=False)}{sep}{inner}"
    if trailing_comma:
        body += ","
    return body


def _insertion_plan(
    keys: list[str], new_key: str, position: str
) -> tuple[str, str | None]:
    """
    Return (mode, ref_key) where mode is 'before'|'after' and ref_key is an existing key.
    For empty keys list, ref_key is None and mode is 'empty'.
    """
    if new_key in keys:
        raise ValueError(f"Key already exists: {new_key!r}")

    if position.startswith("after:"):
        after = position[len("after:") :]
        if after not in keys:
            raise ValueError(f"--after: key not found: {after!r}")
        return "after", after

    if position.startswith("before:"):
        before = position[len("before:") :]
        if before not in keys:
            raise ValueError(f"--before: key not found: {before!r}")
        return "before", before

    if position == "alpha":
        idx = 0
        for i, k in enumerate(keys):
            if new_key.lower() < k.lower():
                idx = i
                break
            idx = i + 1
        if not keys:
            return "empty", None
        if idx == 0:
            return "before", keys[0]
        if idx == len(keys):
            return "after", keys[-1]
        return "before", keys[idx]

    raise ValueError(f"Unknown position {position!r}")


def surgical_add_string_entry(
    raw: str,
    *,
    new_key: str,
    entry: OrderedDict[str, Any],
    position: str,
) -> str:
    """
    Insert a new strings entry without reformatting unrelated bytes of the file.
    """
    indent, colon_space = _infer_style(raw)
    inner_lo, inner_hi = find_strings_object_inner_span(raw)

    data, _ = loads_ordered(raw)
    strings = data.get("strings")
    if not isinstance(strings, OrderedDict):
        raise ValueError("Invalid catalog: missing strings object")
    keys = list(strings.keys())

    mode, ref = _insertion_plan(keys, new_key, position)

    if mode == "empty":
        # "strings": { ... } with no keys — insert before the closing brace of strings.
        m = re.search(r'"strings"\s*:\s*\{', raw)
        assert m is not None
        brace_open = m.end() - 1
        brace_close = match_brace_object(raw, brace_open)
        close_idx = brace_close - 1
        frag = emit_strings_entry_fragment(
            new_key, entry, indent=indent, colon_space=colon_space, trailing_comma=False
        )
        return raw[:close_idx] + "\n" + frag + "\n" + raw[close_idx:]

    assert ref is not None
    span = find_key_entry_span(raw, ref, inner_lo, inner_hi)
    if span is None:
        raise ValueError(f"Could not locate key {ref!r} in file text")

    line_start, end_after_ref = span

    if mode == "before":
        frag = emit_strings_entry_fragment(
            new_key, entry, indent=indent, colon_space=colon_space, trailing_comma=True
        )
        return raw[:line_start] + frag + "\n" + raw[line_start:]

    # after
    assert mode == "after"
    is_last = keys[-1] == ref
    if not is_last:
        frag = emit_strings_entry_fragment(
            new_key, entry, indent=indent, colon_space=colon_space, trailing_comma=True
        )
        return raw[:end_after_ref] + "\n" + frag + "\n" + raw[end_after_ref:]

    # after last key: comma after the previous entry's closing '}', then the new last entry (no trailing comma)
    frag = emit_strings_entry_fragment(
        new_key, entry, indent=indent, colon_space=colon_space, trailing_comma=False
    )
    return raw[:end_after_ref] + "," + "\n" + frag + "\n" + raw[end_after_ref:]


def cmd_roundtrip(path: Path) -> int:
    """Verify load + emit is byte-identical (for tooling tests)."""
    raw = path.read_text(encoding="utf-8")
    indent, colon_space = _infer_style(raw)
    data, trailer = loads_ordered(raw)
    out = format_catalog(data, indent=indent, colon_space=colon_space, trailer=trailer)
    if out != raw:
        sys.stderr.write(f"Round-trip mismatch for {path}\n")
        sys.stderr.write(f"  original length {len(raw)}, out length {len(out)}\n")
        # Find first diff offset
        for i, (a, b) in enumerate(zip(raw, out)):
            if a != b:
                sys.stderr.write(f"  first diff at {i}: {a!r} vs {b!r}\n")
                break
        else:
            if len(raw) != len(out):
                sys.stderr.write("  lengths differ\n")
        return 1
    return 0


def cmd_query(path: Path, args: argparse.Namespace) -> int:
    raw = path.read_text(encoding="utf-8")
    data, _ = loads_ordered(raw)
    strings = data.get("strings")
    if not isinstance(strings, OrderedDict):
        print("Invalid catalog: missing strings object", file=sys.stderr)
        return 1

    if args.query_action == "list-keys":
        for k in strings.keys():
            print(k)
        return 0

    if args.query_action == "has":
        key = args.key
        print("yes" if key in strings else "no")
        return 0 if key in strings else 1

    if args.query_action == "get":
        key = args.key
        if key not in strings:
            print(f"Key not found: {key!r}", file=sys.stderr)
            return 1
        print(json.dumps(strings[key], ensure_ascii=False, indent=2))
        return 0

    if args.query_action == "meta":
        print(
            json.dumps(
                {
                    "sourceLanguage": data.get("sourceLanguage"),
                    "version": data.get("version"),
                },
                indent=2,
            )
        )
        return 0

    raise AssertionError("unknown query action")


def _build_simple_string_entry(
    *,
    en_value: str,
    comment: str | None,
    locale_values: dict[str, str] | None,
    copy_from: OrderedDict[str, Any] | None,
) -> OrderedDict[str, Any]:
    """Build a standard manual string entry (stringUnit per locale, no variations)."""
    locs: OrderedDict[str, Any] = OrderedDict()

    if locale_values:
        for loc, val in locale_values.items():
            locs[loc] = OrderedDict(
                [
                    (
                        "stringUnit",
                        OrderedDict([("state", "translated"), ("value", val)]),
                    )
                ]
            )
    elif copy_from is not None:
        template_locs = copy_from.get("localizations")
        if not isinstance(template_locs, OrderedDict):
            raise ValueError("copy_from entry has no localizations object")
        for loc in template_locs.keys():
            locs[loc] = OrderedDict(
                [
                    (
                        "stringUnit",
                        OrderedDict([("state", "translated"), ("value", en_value)]),
                    )
                ]
            )
    else:
        locs["en"] = OrderedDict(
            [
                (
                    "stringUnit",
                    OrderedDict([("state", "translated"), ("value", en_value)]),
                )
            ]
        )

    entry: OrderedDict[str, Any] = OrderedDict()
    if comment:
        entry["comment"] = comment
    entry["extractionState"] = "manual"
    entry["localizations"] = locs
    return entry


def cmd_add(path: Path, args: argparse.Namespace) -> int:
    raw = path.read_text(encoding="utf-8")
    data, _ = loads_ordered(raw)
    strings = data.get("strings")
    if not isinstance(strings, OrderedDict):
        print("Invalid catalog: missing strings object", file=sys.stderr)
        return 1

    copy_from_entry = None
    if args.copy_locales_from:
        if args.copy_locales_from not in strings:
            print(
                f"--copy-locales-from: key not found: {args.copy_locales_from!r}",
                file=sys.stderr,
            )
            return 1
        copy_from_entry = strings[args.copy_locales_from]

    locale_values = None
    if args.locale:
        locale_values = {}
        for pair in args.locale:
            if "=" not in pair:
                print(
                    f"Invalid --locale (expected loc=value): {pair!r}", file=sys.stderr
                )
                return 1
            loc, _, val = pair.partition("=")
            locale_values[loc.strip()] = val

    entry = _build_simple_string_entry(
        en_value=args.en,
        comment=args.comment,
        locale_values=locale_values,
        copy_from=copy_from_entry,
    )

    pos: str
    if args.after:
        pos = f"after:{args.after}"
    elif args.before:
        pos = f"before:{args.before}"
    else:
        pos = "alpha"

    if args.new_key in strings:
        print(f"Key already exists: {args.new_key!r}", file=sys.stderr)
        return 1

    try:
        out = surgical_add_string_entry(
            raw, new_key=args.new_key, entry=entry, position=pos
        )
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 1

    try:
        loads_ordered(out)
    except (json.JSONDecodeError, ValueError, TypeError) as exc:
        print(f"Result is not valid catalog JSON: {exc}", file=sys.stderr)
        return 1
    if args.dry_run:
        sys.stdout.write(out)
        return 0

    path.write_text(out, encoding="utf-8")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Query and edit .xcstrings catalogs.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_q = sub.add_parser("query", help="Read-only inspection")
    p_q.add_argument("path", type=Path)
    p_q.add_argument(
        "query_action",
        choices=["list-keys", "get", "has", "meta"],
        help="list-keys | get KEY | has KEY | meta",
    )
    p_q.add_argument("key", nargs="?", help="String key (for get/has)")

    p_a = sub.add_parser("add", help="Insert a simple manual string entry")
    p_a.add_argument("path", type=Path)
    p_a.add_argument("new_key", help="JSON string key (e.g. settingsTitle)")
    p_a.add_argument("--en", required=True, dest="en", help="English string value")
    p_a.add_argument("--comment", help="Optional translator comment")
    p_a.add_argument(
        "--locale",
        action="append",
        dest="locale",
        help="Additional locale value loc=value (repeatable). Implies explicit locale set.",
    )
    p_a.add_argument(
        "--copy-locales-from",
        help="Copy locale codes from an existing key; values default to --en until translated.",
    )
    p_a.add_argument("--after", help="Insert after this existing key")
    p_a.add_argument("--before", help="Insert before this existing key")
    p_a.add_argument(
        "--dry-run",
        action="store_true",
        help="Print result to stdout instead of writing the file",
    )

    p_r = sub.add_parser(
        "roundtrip", help="Verify load+emit equals input (internal check)"
    )
    p_r.add_argument("path", type=Path)

    ns = parser.parse_args()

    if ns.command == "query":
        if ns.query_action in ("get", "has") and not ns.key:
            parser.error("get and has require a key argument")
        if ns.query_action in ("list-keys", "meta") and ns.key:
            parser.error("list-keys and meta do not take a key")
        return cmd_query(ns.path, ns)

    if ns.command == "add":
        if bool(ns.after) + bool(ns.before) > 1:
            parser.error("Use at most one of --after and --before")
        if ns.locale and ns.copy_locales_from:
            parser.error("Use either --locale ... or --copy-locales-from, not both")
        return cmd_add(ns.path, ns)

    if ns.command == "roundtrip":
        return cmd_roundtrip(ns.path)

    raise AssertionError("unhandled command")


if __name__ == "__main__":
    raise SystemExit(main())
