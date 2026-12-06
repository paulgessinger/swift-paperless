"""Tests for the changelog.d / build-tag notes logic in scripts/changelog.py.

Every test runs against a throwaway git repository; `archive` has `gh` stubbed.
"""

import json
from pathlib import Path
import subprocess
from unittest.mock import patch

import pytest
from typer.testing import CliRunner

import changelog

runner = CliRunner()

HEADER = (changelog.TOOL_ROOT / changelog.TEST_NOTES_HEADER).read_text().strip()


class Repo:
    def __init__(self, root: Path):
        self.root = root
        self.git("init", "-q", "-b", "main")

    def git(self, *args: str) -> str:
        return subprocess.run(
            [
                "git",
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@example.com",
                "-c",
                "commit.gpgsign=false",
                "-c",
                "tag.gpgsign=false",
                *args,
            ],
            cwd=self.root,
            check=True,
            capture_output=True,
            text=True,
        ).stdout

    def write(self, path: str, text: str) -> None:
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def version(self, version: str) -> None:
        self.write(
            changelog.VERSION_XCCONFIG,
            "// MARKETING_VERSION is the source of truth\n"
            f"MARKETING_VERSION = {version}\n"
            "CURRENT_PROJECT_VERSION = 1\n",
        )

    def note(self, name: str, text: str) -> None:
        self.write(f"{changelog.NOTES_DIR}/{name}.md", text)

    def commit(self, message: str = "change") -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)

    def tag(self, name: str, ref: str = "HEAD") -> None:
        self.git("tag", name, ref)


@pytest.fixture
def repo(tmp_path, monkeypatch) -> Repo:
    # Keep the developer's git configuration (hooks, signing, tag sorting) out.
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(tmp_path / "gitconfig"))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.setattr(changelog, "REPO_ROOT", tmp_path)
    return Repo(tmp_path)


@pytest.fixture
def history(repo: Repo) -> Repo:
    """Version 1.0.0 with builds 10 and 11 tagged and one note pending."""
    repo.version("1.0.0")
    repo.note("alpha", "- Alpha\n")
    repo.commit()
    repo.tag("builds/1.0.0/10")
    repo.note("bravo", "\n- Bravo\n\n")
    repo.commit()
    repo.tag("builds/1.0.0/11")
    repo.note("charlie", "- Charlie\n")
    repo.commit()
    return repo


def invoke(*args: str):
    result = runner.invoke(changelog.app, list(args))
    assert result.exit_code == 0, result.output
    return result


# base / delta / current


def test_base_is_latest_reachable_build_tag(history):
    assert invoke("base").stdout == "builds/1.0.0/11\n"
    assert invoke("base", "builds/1.0.0/11~1").stdout == "builds/1.0.0/10\n"


def test_base_ignores_tags_without_version_component(repo):
    repo.version("1.0.0")
    repo.commit()
    repo.tag("builds/v90")
    repo.tag("v1.0.0")
    assert invoke("base").stdout == ""


def test_delta_is_notes_added_since_last_build_tag(history):
    assert invoke("delta").stdout == "- Charlie\n"


def test_delta_is_empty_on_a_tagged_commit(history):
    history.tag("builds/1.0.0/12")
    assert invoke("delta").stdout == ""


def test_delta_without_any_build_tag_is_every_note(repo):
    repo.version("1.0.0")
    repo.note("a", "- One\n")
    repo.note("b", "- Two\n")
    repo.commit()
    assert invoke("delta").stdout == "- One\n- Two\n"


def test_delta_skips_renames_removals_and_blank_lines(history):
    history.git("mv", "changelog.d/alpha.md", "changelog.d/alpha-renamed.md")
    history.git("rm", "-q", "changelog.d/bravo.md")
    history.note("delta", "\n- Delta one\n\n- Delta two\n\n")
    history.commit()
    assert changelog.delta("HEAD") == "- Charlie\n- Delta one\n- Delta two"


def test_reworded_note_is_published_again(history):
    history.note("alpha", "- Alpha, reworded\n")
    history.commit()
    assert changelog.delta("HEAD") == "- Alpha, reworded\n- Charlie"


def test_delta_after_version_bump_only_has_new_notes(history):
    history.tag("builds/1.0.0/12")
    history.git("rm", "-rq", changelog.NOTES_DIR)
    history.version("1.1.0")
    history.note("new", "- Fresh\n")
    history.commit("bump")
    assert invoke("base").stdout == "builds/1.0.0/12\n"
    assert invoke("delta").stdout == "- Fresh\n"


def test_current_lists_all_notes_at_ref(history):
    assert invoke("current").stdout == "- Alpha\n- Bravo\n- Charlie\n"
    assert invoke("current", "builds/1.0.0/10").stdout == "- Alpha\n"


def test_current_reads_ref_not_working_tree(history):
    history.note("uncommitted", "- Not yet\n")
    assert "Not yet" not in invoke("current").stdout


def test_current_is_silent_without_notes(repo):
    repo.version("1.0.0")
    repo.commit()
    assert invoke("current").stdout == ""


def test_unknown_ref_prints_nothing(history):
    assert invoke("current", "no-such-ref").stdout == ""
    assert invoke("delta", "no-such-ref").stdout == ""


def test_version_at_ignores_comments(history):
    assert changelog.version_at("HEAD") == "1.0.0"
    assert changelog.version_at("no-such-ref") == ""


# test-notes


def test_test_notes_has_one_section_per_build_newest_first(history):
    out = invoke("test-notes", "--build", "12").stdout
    assert out == (
        f"{HEADER}\n\n"
        "1.0.0 (12)\n\n- Charlie\n\n"
        "1.0.0 (11)\n\n- Bravo\n\n"
        "1.0.0 (10)\n\n- Alpha\n"
    )


def test_test_notes_without_build_number_uses_bare_version(history):
    out = invoke("test-notes").stdout
    assert "\n\n1.0.0\n\n- Charlie\n\n1.0.0 (11)" in out


def test_test_notes_skips_builds_without_notes(history):
    history.tag("builds/1.0.0/12")
    history.commit("rebuild, no notes")
    history.tag("builds/1.0.0/13")
    out = invoke("test-notes", "--build", "14").stdout
    assert "(13)" not in out
    assert "(14)" not in out
    assert out == (
        f"{HEADER}\n\n"
        "1.0.0 (12)\n\n- Charlie\n\n"
        "1.0.0 (11)\n\n- Bravo\n\n"
        "1.0.0 (10)\n\n- Alpha\n"
    )


def test_test_notes_scoped_to_current_version(history):
    history.tag("builds/1.0.0/12")
    history.git("rm", "-rq", changelog.NOTES_DIR)
    history.version("1.1.0")
    history.note("one", "- One\n")
    history.commit()
    history.tag("builds/v1.1.0/13")  # legacy spelling
    history.note("two", "- Two\n")
    history.commit()
    out = invoke("test-notes", "--build", "14").stdout
    assert out == (f"{HEADER}\n\n" "1.1.0 (14)\n\n- Two\n\n" "1.1.0 (13)\n\n- One\n")


def test_test_notes_first_build_ever_includes_every_note(repo):
    repo.version("2.0.0")
    repo.note("a", "- A\n")
    repo.commit()
    repo.tag("builds/2.0.0/1")
    repo.note("b", "- B\n")
    repo.commit()
    out = invoke("test-notes", "--build", "2").stdout
    assert out == f"{HEADER}\n\n2.0.0 (2)\n\n- B\n\n2.0.0 (1)\n\n- A\n"


def test_test_notes_without_version_is_just_the_header(repo):
    repo.note("a", "- A\n")
    repo.commit()
    assert invoke("test-notes").stdout == f"{HEADER}\n"


def test_test_notes_drops_oldest_builds_to_fit(repo):
    repo.version("1.0.0")
    for build in range(1, 5):
        lines = "".join(f"- Build {build} line {i:03} {'x' * 40}\n" for i in range(25))
        repo.note(f"b{build}", lines)
        repo.commit()
        repo.tag(f"builds/1.0.0/{build}")
    repo.note("pending", "- Pending\n")
    repo.commit()
    out = invoke("test-notes", "--build", "5").stdout.rstrip("\n")
    assert len(out) <= changelog.NOTES_MAX_CHARS
    assert out.endswith(changelog.TRUNCATION_POINTER)
    assert "1.0.0 (5)\n\n- Pending" in out
    assert "- Build 4 line 024" in out  # newest tagged builds survive whole
    assert "1.0.0 (1)" not in out and "Build 1 line" not in out


# fit / fit_text / fit_sections


def test_fit_text_strips_pictographs():
    text = "- New 🎉 feature ❤️ for 🇩🇪 users 👨‍👩‍👧 and 1️⃣ keycaps"
    assert changelog.fit_text(text) == ("- New  feature  for  users  and 1 keycaps")


def test_fit_text_keeps_short_text_and_strips_trailing_whitespace():
    assert changelog.fit_text("- A\n- B\n\n") == "- A\n- B"


def test_fit_text_exactly_at_limit_is_untouched():
    text = "x" * changelog.NOTES_MAX_CHARS
    assert changelog.fit_text(text) == text


def test_fit_text_trims_whole_lines_and_adds_pointer():
    lines = [f"- line {i:04} {'y' * 50}" for i in range(200)]
    out = changelog.fit_text("\n".join(lines))
    assert len(out) <= changelog.NOTES_MAX_CHARS
    assert out.endswith(changelog.TRUNCATION_POINTER)
    body = out.removesuffix(changelog.TRUNCATION_POINTER).split("\n")
    assert body == lines[: len(body)]
    assert len(body) > 10


def test_fit_text_limit_counts_after_emoji_removal():
    text = "a" * (changelog.NOTES_MAX_CHARS - 1) + "🎉" * 50
    assert changelog.fit_text(text) == "a" * (changelog.NOTES_MAX_CHARS - 1)


def test_fit_sections_keeps_everything_that_fits():
    assert changelog.fit_sections("H", ["S2", "S1"]) == "H\n\nS2\n\nS1"


def test_fit_sections_trims_single_oversized_build_by_line():
    big = "1.0.0 (2)\n\n" + "\n".join(f"- {i} {'z' * 60}" for i in range(100))
    out = changelog.fit_sections("H", [big, "1.0.0 (1)\n\n- old"])
    assert out.startswith("H\n\n1.0.0 (2)\n\n- 0 ")
    assert out.endswith(changelog.TRUNCATION_POINTER)
    assert "- old" not in out
    assert len(out) <= changelog.NOTES_MAX_CHARS


def test_fit_sections_never_splits_a_build():
    section = "\n".join(f"- {i} {'w' * 60}" for i in range(25))
    sections = [f"v ({n})\n\n{section}" for n in (4, 3, 2, 1)]
    out = changelog.fit_sections("H", sections)
    body = out.removesuffix(changelog.TRUNCATION_POINTER)
    assert out.endswith(changelog.TRUNCATION_POINTER)
    kept = [s for s in sections if s in body]
    assert kept == sections[: len(kept)] and 0 < len(kept) < 4
    assert body == "\n\n".join(["H", *kept])


def test_fit_command_reads_stdin():
    result = runner.invoke(changelog.app, ["fit"], input="- Hi 🚀\n\n")
    assert result.exit_code == 0
    assert result.stdout == "- Hi\n"


# archive


def release(tag: str, body: str | None, prerelease: bool = True) -> str:
    return json.dumps({"tag_name": tag, "body": body, "prerelease": prerelease})


def run_archive(stdout: str = "", returncode: int = 0, stderr: str = ""):
    completed = subprocess.CompletedProcess(["gh"], returncode, stdout, stderr)
    with (
        patch.object(changelog.shutil, "which", return_value="/usr/bin/gh"),
        patch.object(changelog.subprocess, "run", return_value=completed) as run,
    ):
        result = runner.invoke(changelog.app, ["archive"])
    return result, run


def test_archive_writes_prereleases_newest_first(repo):
    stdout = "\n".join(
        [
            release("builds/1.1.0/12", "- Twelve  \r\n- More\r\n\r\n"),
            release("builds/v1.0.0/10", "- Ten"),
            "",
            release("builds/1.1.0/13", "\n- Thirteen\n"),
            release("builds/1.1.0/11", None),  # rebuild without notes
            release("builds/1.1.0/14", "- Draft", prerelease=False),
            release("v1.1.0", "- App Store release"),
            release("builds/v90", "- Old style"),
        ]
    )
    result, run = run_archive(stdout)
    assert result.exit_code == 0, result.output
    assert run.call_args.args[0][:2] == ["gh", "api"]
    text = (repo.root / changelog.ARCHIVE_FILE).read_text()
    header, entries = text.split("\n\n", 1)
    assert header.startswith("# Offline copy")
    assert entries == (
        "1.1.0 (13)\n\n- Thirteen\n\n"
        "1.1.0 (12)\n\n- Twelve\n- More\n\n"
        "1.0.0 (10)\n\n- Ten\n"
    )
    assert f"Wrote {changelog.ARCHIVE_FILE} ({text.count(chr(10))} lines)" in (
        result.output
    )


def test_archive_refuses_to_blank_the_file(repo):
    archive = repo.root / changelog.ARCHIVE_FILE
    archive.write_text("keep me\n")
    result, _ = run_archive(release("builds/1.0.0/1", "  \n"))
    assert result.exit_code == 1
    assert "refusing to blank" in result.output
    assert archive.read_text() == "keep me\n"


def test_archive_reports_gh_failure(repo):
    result, _ = run_archive(returncode=1, stderr="HTTP 401\n")
    assert result.exit_code == 1
    assert "gh api failed: HTTP 401" in result.output
    assert not (repo.root / changelog.ARCHIVE_FILE).exists()


def test_archive_requires_gh(repo):
    with (
        patch.object(changelog.shutil, "which", return_value=None),
        patch.object(changelog.subprocess, "run") as run,
    ):
        result = runner.invoke(changelog.app, ["archive"])
    assert result.exit_code == 1
    assert "gh not found" in result.output
    run.assert_not_called()
