import json
from pathlib import Path

import pytest

import changes

ALL = list(changes.PACKAGE_DEPENDENCIES)


def packages(outputs: dict[str, str]) -> list[str]:
    return json.loads(outputs["packages"])


@pytest.mark.parametrize(
    ("matched", "expected"),
    [
        (
            {"app", "common"},
            ["Common", "DataModel", "Networking", "Persistence", "AppShared"],
        ),
        ({"app", "datamodel"}, ["DataModel", "Networking", "Persistence", "AppShared"]),
        ({"app", "networking"}, ["Networking", "AppShared"]),
        ({"app", "persistence"}, ["Persistence", "AppShared"]),
        ({"app", "appshared"}, ["AppShared"]),
        ({"app", "scanning"}, ["Scanning"]),
        ({"app", "toolchain"}, ALL),
        ({"app"}, []),
    ],
)
def test_packages_follow_dependencies(matched, expected):
    outputs = changes.decide(matched, draft=False)
    assert packages(outputs) == expected
    assert outputs["macos"] == "true"


def test_no_change_list_runs_everything():
    outputs = changes.decide(None, draft=False)
    assert packages(outputs) == ALL
    assert outputs["app"] == "true"
    assert outputs["skips"] == ""


def test_tooling_only_skips_macos():
    outputs = changes.decide({"scripts"}, draft=False)
    assert outputs["macos"] == "false"
    assert outputs["skips"] == "macos,telemetry-collector"


def test_draft_skips_macos():
    outputs = changes.decide({"app", "common"}, draft=True)
    assert outputs["macos"] == "false"
    assert outputs["skips"] == "macos,release-tools,telemetry-collector"


def test_parse_changes():
    assert changes.parse_changes('["app"]', '["common","scripts"]') == {
        "app",
        "common",
        "scripts",
    }
    assert changes.parse_changes('["app"]', "[]") == {"app"}
    assert changes.parse_changes("", '["common"]') is None
    assert changes.parse_changes(None, None) is None


def test_main_writes_outputs(tmp_path: Path, monkeypatch, capsys):
    output = tmp_path / "output"
    monkeypatch.setenv("GITHUB_OUTPUT", str(output))
    monkeypatch.setenv("APP_CHANGES", '["app"]')
    monkeypatch.setenv("TOOL_CHANGES", '["scanning"]')
    monkeypatch.setenv("DRAFT", "false")
    changes.main()
    written = output.read_text()
    assert written == capsys.readouterr().out
    assert 'packages=["Scanning"]\n' in written
    assert "macos=true\n" in written
