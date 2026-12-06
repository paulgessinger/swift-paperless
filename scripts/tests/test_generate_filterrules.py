"""Offline tests for generate_filterrules.py.

The script does all its work at import time, so each test runs it with
`runpy` after stubbing the upstream download, `which`, `gh` and swiftformat.
"""

import io
import json
from pathlib import Path
import re
import runpy
import subprocess
import sys
import urllib.request

import pytest

SCRIPTS = Path(__file__).resolve().parents[1]
SCRIPT = SCRIPTS / "generate_filterrules.py"
COMMITTED = (
    SCRIPTS.parent / "DataModel" / "Sources" / "DataModel" / "FilterRuleType.swift"
)
DEFAULT_URL = (
    "https://raw.githubusercontent.com/paperless-ngx/paperless-ngx/dev/"
    "src-ui/src/app/data/filter-rule-type.ts"
)

# Shaped like upstream's filter-rule-type.ts: id constants, then the rule array,
# then the interface whose braces the script skips as the last group.
SMALL_SOURCE = """\
export const FILTER_TITLE = 0
export const FILTER_CORRESPONDENT = 3
export const FILTER_HAS_TAGS_ALL = 6
export const FILTER_FULLTEXT_QUERY = 20

export const NEGATIVE_NULL_FILTER_VALUE = -1
export const TITLE_VAR = 'title__icontains'

export const FILTER_RULE_TYPES: FilterRuleType[] = [
  {
    id: FILTER_TITLE,
    filtervar: TITLE_VAR,
    datatype: DataType.String,
    multi: false,
  },
  {
    id: FILTER_HAS_TAGS_ALL,
    filtervar: 'tags__id__all',
    datatype: DataType.Tag,
    multi: true,
  },
  {
    id: FILTER_CORRESPONDENT,
    filtervar: 'correspondent__id',
    isnull_filtervar: 'correspondent__isnull',
    datatype: DataType.Correspondent,
    multi: false,
    default: true,
  },
  {
    id: FILTER_FULLTEXT_QUERY,
    filtervar: 'query',
    datatype: 'string',
    multi: false,
  },
]

export interface FilterRuleType {
  id: number
  filtervar: string
}
"""

COMMITS = [
    {
        "sha": "abc123",
        "html_url": "https://github.com/paperless-ngx/paperless-ngx/commit/abc123",
        "commit": {"committer": {"date": "2026-01-02T03:04:05Z"}},
    }
]


class Tools:
    """Fakes for the subprocesses the script runs."""

    def __init__(self, swiftformat: bool = False, gh: bool = True) -> None:
        self.swiftformat = swiftformat
        self.gh = gh
        self.formatted: list[str] = []

    def check_output(self, cmd: list[str]) -> bytes:
        if cmd == ["which", "swiftformat"]:
            if not self.swiftformat:
                raise subprocess.CalledProcessError(1, cmd)
            return b"/fake/swiftformat\n"
        if cmd == ["which", "gh"]:
            if not self.gh:
                raise subprocess.CalledProcessError(1, cmd)
            return b"/fake/gh\n"
        if cmd[:2] == ["/fake/gh", "api"]:
            assert "filter-rule-type.ts" in cmd[2]
            return json.dumps(COMMITS).encode()
        raise AssertionError(f"unexpected command {cmd}")

    def check_call(self, cmd: list[str]) -> int:
        assert cmd[0] == "/fake/swiftformat"
        path = Path(cmd[-1])
        self.formatted.append(path.read_text())
        path.write_text("// formatted\n" + path.read_text())
        return 0


def run(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    source: str,
    tools: Tools | None = None,
    args: list[str] = [],
) -> str:
    execute(monkeypatch, source, tools, args)
    return capsys.readouterr().out


def execute(
    monkeypatch: pytest.MonkeyPatch,
    source: str,
    tools: Tools | None = None,
    args: list[str] = [],
) -> dict:
    """Runs the script and returns its globals."""
    tools = tools or Tools()
    requested: list[str] = []

    def urlopen(url: str) -> io.BytesIO:
        requested.append(url)
        return io.BytesIO(source.encode())

    monkeypatch.setattr(subprocess, "check_output", tools.check_output)
    monkeypatch.setattr(subprocess, "check_call", tools.check_call)
    monkeypatch.setattr(urllib.request, "urlopen", urlopen)
    monkeypatch.setattr(sys, "argv", [str(SCRIPT), *args])
    namespace = runpy.run_path(str(SCRIPT), run_name="__main__")
    assert len(requested) == 1
    return namespace


def section(swift: str, signature: str) -> str:
    """The body of the member whose declaration contains `signature`."""
    start = swift.index(signature)
    end = swift.index("\n  }\n", start)
    return swift[start:end]


def test_renders_cases_raw_values_and_properties(monkeypatch, capsys) -> None:
    swift = run(monkeypatch, capsys, SMALL_SOURCE)

    init = section(swift, "public init?(rawValue: Int)")
    assert re.findall(r"case (\d+): \.(\w+)", init) == [
        ("0", "title"),
        ("3", "correspondent"),
        ("6", "hasTagsAll"),
        ("20", "fulltextQuery"),
    ]
    raw = section(swift, "public var rawValue: Int")
    assert "case .hasTagsAll: 6" in raw

    for name in ("title", "correspondent", "hasTagsAll", "fulltextQuery"):
        assert re.search(rf"^\s*case {name}$", swift, re.MULTILINE)
    assert "case other(Int)" in swift

    data_types = section(swift, "public enum DataType")
    assert re.findall(r"case (\w+)", data_types) == ["correspondent", "string", "tag"]

    # Constants are substituted, both for strings and the DataType enum.
    filter_var = section(swift, "public func filterVar()")
    assert 'case .title: "title__icontains"' in filter_var
    assert "case .hasTagsAll: .tag" in section(swift, "public func dataType()")
    assert "case .fulltextQuery: .string" in section(swift, "public func dataType()")

    is_null = section(swift, "public func isNullFilterVar()")
    assert re.findall(r"case \.(\w+)", is_null) == ["correspondent"]
    defaults = section(swift, "public func defaultValue()")
    assert re.findall(r"case \.(\w+)", defaults) == ["correspondent"]


def test_fulltext_query_is_forced_to_multiple(monkeypatch, capsys) -> None:
    swift = run(monkeypatch, capsys, SMALL_SOURCE)
    multiple = section(swift, "public func multiple()")
    assert re.findall(r"case \.(\w+)", multiple) == ["hasTagsAll", "fulltextQuery"]


def test_header_names_the_upstream_commit(monkeypatch, capsys) -> None:
    swift = run(monkeypatch, capsys, SMALL_SOURCE)
    assert swift.startswith("// This file was autogenerated")
    assert f"// {DEFAULT_URL}\n" in swift
    assert "// Commit: abc123\n" in swift
    assert f"// URL: {COMMITS[0]['html_url']}\n" in swift
    assert "// Date: 2026-01-02T03:04:05Z\n" in swift


def test_header_without_gh(monkeypatch, capsys) -> None:
    swift = run(monkeypatch, capsys, SMALL_SOURCE, Tools(gh=False))
    assert "// Commit: 0\n" in swift
    assert "// URL: Unknown\n" in swift


class NoWhich(Tools):
    """A machine without `which` on PATH."""

    def check_output(self, cmd: list[str]) -> bytes:
        if cmd[0] == "which":
            raise FileNotFoundError(cmd[0])
        return super().check_output(cmd)


def test_runs_without_which(monkeypatch, capsys) -> None:
    swift = run(monkeypatch, capsys, SMALL_SOURCE, NoWhich())
    assert "// Commit: 0\n" in swift
    assert "public enum FilterRuleType" in swift


def test_url_option_is_fetched_and_recorded(monkeypatch, capsys) -> None:
    url = "https://example.invalid/filter-rule-type.ts"
    swift = run(monkeypatch, capsys, SMALL_SOURCE, args=["--url", url])
    assert f"// {url}\n" in swift


def test_output_option_writes_the_file(monkeypatch, capsys, tmp_path) -> None:
    output = tmp_path / "FilterRuleType.swift"
    execute(monkeypatch, SMALL_SOURCE, args=["--output", str(output)])
    assert capsys.readouterr().out == ""
    text = output.read_text()
    assert "public enum FilterRuleType" in text
    assert text.endswith("}\n") and not text.endswith("\n\n")


def test_runs_swiftformat_when_installed(monkeypatch, capsys) -> None:
    tools = Tools(swiftformat=True)
    swift = run(monkeypatch, capsys, SMALL_SOURCE, tools)
    assert len(tools.formatted) == 1
    assert "public enum FilterRuleType" in tools.formatted[0]
    assert swift.startswith("// formatted\n")


def test_rule_without_id_is_an_error(monkeypatch, capsys) -> None:
    source = SMALL_SOURCE.replace("id: FILTER_TITLE,", "", 1)
    with pytest.raises(RuntimeError, match="filter rule id"):
        run(monkeypatch, capsys, source)


def test_override_for_a_missing_rule_is_an_error(monkeypatch, capsys) -> None:
    start = SMALL_SOURCE.index("  {\n    id: FILTER_FULLTEXT_QUERY")
    end = SMALL_SOURCE.index("]\n", start)
    source = SMALL_SOURCE[:start] + SMALL_SOURCE[end:]
    with pytest.raises(RuntimeError, match="fulltextQuery"):
        run(monkeypatch, capsys, source)


# Regression: rebuild upstream's source from the committed Swift file and check
# that regenerating reproduces it, up to whitespace and the commit header.


def _cases(body: str, value: str) -> dict[str, str]:
    return dict(re.findall(rf"case \.(\w+): {value}", body))


def _filter_name(swift_name: str) -> str:
    return "FILTER_" + re.sub(r"(?<!^)([A-Z])", r"_\1", swift_name).upper()


def source_from_committed(swift: str) -> str:
    ids = _cases(section(swift, "public var rawValue: Int"), r"(\d+)")
    filter_vars = _cases(section(swift, "public func filterVar()"), r'"([^"]+)"')
    data_types = _cases(section(swift, "public func dataType()"), r"\.(\w+)")
    defaults = _cases(section(swift, "public func defaultValue()"), "(true)")
    multiples = _cases(section(swift, "public func multiple()"), "(true)")
    is_null = _cases(section(swift, "public func isNullFilterVar()"), r'"([^"]+)"')

    lines = [f"export const {_filter_name(n)} = {i}" for n, i in ids.items()]
    lines += ["", "export const FILTER_RULE_TYPES: FilterRuleType[] = ["]
    for name in ids:
        data_type = data_types[name][0].upper() + data_types[name][1:]
        lines += [
            "  {",
            f"    id: {_filter_name(name)},",
            f"    filtervar: '{filter_vars[name]}',",
            f"    datatype: DataType.{data_type},",
            # fulltextQuery is multiple only through the script's override.
            f"    multi: {str(name in multiples and name != 'fulltextQuery').lower()},",
        ]
        if name in is_null:
            lines.append(f"    isnull_filtervar: '{is_null[name]}',")
        if name in defaults:
            lines.append("    default: true,")
        lines.append("  },")
    lines += ["]", "", "export interface FilterRuleType {", "  id: number", "}", ""]
    return "\n".join(lines)


def tokens(swift: str) -> str:
    code = "\n".join(l for l in swift.splitlines() if not l.startswith("//"))
    return re.sub(r"\s+", "", code)


def test_regenerates_the_committed_filter_rule_types(monkeypatch, capsys) -> None:
    committed = COMMITTED.read_text()
    source = source_from_committed(committed)
    assert source.count("id: FILTER_") == 51

    swift = run(monkeypatch, capsys, source)

    assert tokens(swift) == tokens(committed)
