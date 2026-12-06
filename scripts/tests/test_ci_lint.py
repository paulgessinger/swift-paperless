"""Tests for the CI helpers in .ci/: lint.py and unused_strings.py."""

import json
from pathlib import Path
import subprocess

import pytest
from rich.console import Console
from typer.testing import CliRunner

import lint
import unused_strings

runner = CliRunner()


def write(root: Path, files: dict[str, str | bytes]) -> None:
    for name, content in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, bytes):
            path.write_bytes(content)
        else:
            path.write_bytes(content.encode())


def listed(root: Path) -> list[str]:
    parser = lint.GitignoreParser(root)
    return sorted(
        p.relative_to(root).as_posix() for p in lint.find_all_files(root, parser)
    )


# lint.py: fixes


@pytest.mark.parametrize(
    ("before", "after"),
    [
        ("a  \nb\t\n", "a\nb\n"),
        ("crlf \r\nkeep\r\n", "crlf\r\nkeep\r\n"),
        ("blank\n   \nend", "blank\n\nend"),
        ("no newline  ", "no newline"),
    ],
)
def test_fix_trailing_whitespace(tmp_path, before, after):
    path = tmp_path / "f.txt"
    path.write_bytes(before.encode())
    assert lint.fix_trailing_whitespace(path) is True
    assert path.read_bytes() == after.encode()
    assert lint.fix_trailing_whitespace(path) is False


def test_fix_trailing_whitespace_skips_undecodable_files(tmp_path):
    path = tmp_path / "latin1.txt"
    path.write_bytes(b"caf\xe9  \n")
    assert lint.fix_trailing_whitespace(path) is False
    assert path.read_bytes() == b"caf\xe9  \n"


@pytest.mark.parametrize(
    ("before", "after", "changed"),
    [
        (b"a", b"a\n", True),
        (b"a\n\n\n", b"a\n", True),
        (b"a\r\n\r\n", b"a\n", True),
        (b"\n\n", b"", True),
        (b"a\n", b"a\n", False),
        (b"", b"", False),
    ],
)
def test_fix_eof(tmp_path, before, after, changed):
    path = tmp_path / "f.txt"
    path.write_bytes(before)
    assert lint.fix_eof(path) is changed
    assert path.read_bytes() == after


def test_is_text_file(tmp_path):
    write(
        tmp_path,
        {
            "text.swift": "let a = 1\n",
            "empty.txt": "",
            "image.PNG": "not really an image",
            "nul.bin": b"abc\x00def",
            "control.dat": bytes(range(1, 9)) * 10,
            "utf8.md": "Grüße aus München\n",
        },
    )
    text = {p.name for p in tmp_path.iterdir() if lint.is_text_file(p)}
    assert text == {"text.swift", "empty.txt", "utf8.md"}
    assert lint.is_text_file(tmp_path / "missing.txt") is False


@pytest.mark.xfail(
    strict=True,
    reason="UTF-8 continuation bytes 0x80-0x9F count as control characters, so "
    "emoji-dense UTF-8 text is classified as binary and never linted.",
)
def test_is_text_file_accepts_emoji_heavy_utf8(tmp_path):
    path = tmp_path / "emoji.md"
    path.write_text("- 🎉🚀✨🔥\n" * 10, encoding="utf-8")
    assert lint.is_text_file(path)


# lint.py: which files are scanned


def test_find_all_files_honours_gitignore(tmp_path):
    write(
        tmp_path,
        {
            ".gitignore": "# comment\n\n*.log\n!keep.log\n/top.txt\nout/\n",
            "a.log": "x\n",
            "keep.log": "x\n",
            "top.txt": "x\n",
            "sub/top.txt": "x\n",
            "out/f.txt": "x\n",
            "sub/out/f.txt": "x\n",
            "sub/.gitignore": "*.tmp\n/local\n",
            "sub/x.tmp": "x\n",
            "sub/local": "x\n",
            "local": "x\n",
            "ok.txt": "x\n",
        },
    )
    assert listed(tmp_path) == [
        ".gitignore",
        "keep.log",
        "local",
        "ok.txt",
        "sub/.gitignore",
        "sub/top.txt",
    ]


def test_find_all_files_skips_tool_directories_and_binaries(tmp_path):
    write(
        tmp_path,
        {
            ".git/config": "x \n",
            ".build/out.txt": "x \n",
            "build/out.txt": "x \n",
            "DerivedData/x.txt": "x \n",
            "__pycache__/x.txt": "x \n",
            "Assets/icon.png": "x \n",
            "Sources/main.swift": "x \n",
        },
    )
    assert listed(tmp_path) == ["Sources/main.swift"]


@pytest.mark.xfail(
    strict=True,
    reason="A pattern without a slash in a nested .gitignore only matches direct "
    "children of that directory; git matches it at any depth below it.",
)
def test_nested_gitignore_patterns_apply_at_any_depth(tmp_path):
    write(
        tmp_path,
        {
            "sub/.gitignore": "*.tmp\nsecret\n",
            "sub/deep/y.tmp": "x\n",
            "sub/deep/secret": "x\n",
        },
    )
    assert listed(tmp_path) == ["sub/.gitignore"]


# lint.py: CLI


@pytest.fixture
def messy(tmp_path, monkeypatch) -> Path:
    monkeypatch.setattr(lint, "console", Console(width=500))
    write(
        tmp_path,
        {
            ".gitignore": "ignored.txt\n",
            "ignored.txt": "x  \n\n\n",
            "clean.txt": "fine\n",
            "trailing.txt": "a  \nb\n",
            "eof.txt": "a\n\n\n",
            "icon.png": "x  ",
        },
    )
    return tmp_path


def test_whitespace_command(messy):
    result = runner.invoke(lint.app, ["whitespace", "--root", str(messy)])
    assert result.exit_code == 0, result.output
    assert "Fixed: trailing.txt" in result.output
    assert "1 file(s)" in result.output
    assert (messy / "trailing.txt").read_text() == "a\nb\n"
    assert (messy / "ignored.txt").read_text() == "x  \n\n\n"
    assert (messy / "icon.png").read_text() == "x  "

    result = runner.invoke(lint.app, ["whitespace", "--root", str(messy)])
    assert "No trailing whitespace found" in result.output


def test_eof_command(messy):
    result = runner.invoke(lint.app, ["eof", "--root", str(messy)])
    assert result.exit_code == 0, result.output
    assert "Fixed: eof.txt" in result.output
    assert (messy / "eof.txt").read_text() == "a\n"
    assert (messy / "ignored.txt").read_text() == "x  \n\n\n"

    result = runner.invoke(lint.app, ["eof", "--root", str(messy)])
    assert "All files end with newline" in result.output


def test_all_command(messy):
    result = runner.invoke(lint.app, ["all", "--root", str(messy)])
    assert result.exit_code == 0, result.output
    assert (messy / "trailing.txt").read_text() == "a\nb\n"
    assert (messy / "eof.txt").read_text() == "a\n"
    assert (messy / "clean.txt").read_text() == "fine\n"


# unused_strings.py


def text(result) -> str:
    """CLI output with whitespace and line breaks collapsed."""
    return " ".join(result.output.split())


CATALOG = unused_strings.DEFAULT_CATALOGS.replace("*", "App")


def catalog(*keys: str, dump=unused_strings.dump_catalog) -> str:
    return dump(
        {
            "sourceLanguage": "en",
            "strings": {key: {"comment": f"About {key}"} for key in keys},
            "version": "1.0",
        }
    )


@pytest.fixture
def strings_repo(tmp_path, monkeypatch) -> Path:
    # Wide enough that rich never folds a catalog path, whatever COLUMNS says.
    monkeypatch.setattr(unused_strings, "console", Console(width=500))
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(tmp_path / "gitconfig"))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    repo = tmp_path / "repo"
    write(
        repo,
        {
            CATALOG: catalog("usedKey", "unusedKey", "Some text %@"),
            "App/View.swift": "Text(.app(.usedKey))\n",
            "App/Other.swift": "let unusedKey = 1  // not a member reference\n",
            "notes.txt": ".unusedKey\n",
        },
    )
    subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
    subprocess.run(["git", "add", "-A"], cwd=repo, check=True)
    # Untracked Swift files do not count as references.
    write(repo, {"Scratch.swift": "_ = .unusedKey\n"})
    monkeypatch.chdir(repo / "App")
    return repo


def test_unused_strings_reports_and_fails(strings_repo):
    result = runner.invoke(unused_strings.app, [])
    assert result.exit_code == 1, result.output
    assert f"{CATALOG} (1 unused)" in text(result)
    assert "unusedKey" in text(result).split()
    assert "usedKey" not in text(result).split()
    assert "skipped 1 key(s)" in text(result)
    assert (strings_repo / CATALOG).read_text() == catalog(
        "usedKey", "unusedKey", "Some text %@"
    )


def test_unused_strings_passes_when_all_used(strings_repo):
    write(strings_repo, {"App/More.swift": "Text(.app(.unusedKey))\n"})
    subprocess.run(["git", "add", "-A"], cwd=strings_repo, check=True)
    result = runner.invoke(unused_strings.app, [])
    assert result.exit_code == 0, result.output
    assert "No unused localization keys" in text(result)


def test_unused_strings_remove_rewrites_catalog(strings_repo):
    result = runner.invoke(unused_strings.app, ["--remove"])
    assert result.exit_code == 0, result.output
    assert "Removed 1 unused key(s)" in text(result)
    assert (strings_repo / CATALOG).read_text() == catalog("usedKey", "Some text %@")


def test_unused_strings_remove_refuses_foreign_formatting(strings_repo):
    path = strings_repo / CATALOG
    original = catalog("usedKey", "unusedKey", dump=lambda d: json.dumps(d) + "\n")
    path.write_text(original)
    result = runner.invoke(unused_strings.app, ["--remove"])
    assert result.exit_code == 2, result.output
    assert "refusing to rewrite" in text(result)
    assert path.read_text() == original


def test_unused_strings_catalogs_option(strings_repo):
    write(strings_repo, {"Other/Intents.xcstrings": catalog("intentOnly")})
    subprocess.run(["git", "add", "-A"], cwd=strings_repo, check=True)

    result = runner.invoke(unused_strings.app, [])
    assert "intentOnly" not in text(result)

    result = runner.invoke(unused_strings.app, ["--catalogs", "Other/*.xcstrings"])
    assert result.exit_code == 1
    assert "Other/Intents.xcstrings (1 unused)" in text(result)
    assert "unusedKey" not in text(result)
