"""Tests for bump.py, which rewrites MARKETING_VERSION / CURRENT_PROJECT_VERSION."""

from pathlib import Path
import runpy
from unittest.mock import patch

import pytest

XCCONFIG = """\
// MARKETING_VERSION is the source of truth; bump it with `just set-version`.
// CURRENT_PROJECT_VERSION = 1 is only a placeholder.

MARKETING_VERSION = 1.12.0
CURRENT_PROJECT_VERSION = 208
"""


def bump(*args: str) -> int:
    """Run bump.py as `python bump.py ARGS`; it calls app() at import time."""
    with patch("sys.argv", ["bump.py", *args]):
        with pytest.raises(SystemExit) as exit:
            runpy.run_module("bump", run_name="__main__")
    return exit.value.code


@pytest.fixture
def config(tmp_path: Path) -> Path:
    path = tmp_path / "Version.xcconfig"
    path.write_text(XCCONFIG)
    return path


@pytest.mark.parametrize("given", ["1.13.0", "v1.13.0"])
def test_version_rewrites_only_the_setting(config, given):
    assert bump("version", str(config), given) == 0
    assert config.read_text() == XCCONFIG.replace(
        "MARKETING_VERSION = 1.12.0", "MARKETING_VERSION = 1.13.0"
    )


def test_version_normalises_spacing(tmp_path):
    path = tmp_path / "Version.xcconfig"
    path.write_text("MARKETING_VERSION=1.0.0\nCURRENT_PROJECT_VERSION=5\n")
    assert bump("version", str(path), "2.0.10") == 0
    assert path.read_text() == "MARKETING_VERSION = 2.0.10\nCURRENT_PROJECT_VERSION=5\n"


@pytest.mark.parametrize("given", ["1.13", "next", ""])
def test_version_rejects_invalid_versions(config, given):
    with pytest.raises(ValueError, match="Invalid version"):
        bump("version", str(config), given)
    assert config.read_text() == XCCONFIG


def test_build_rewrites_only_the_setting(config):
    assert bump("build", str(config), "301") == 0
    assert config.read_text() == XCCONFIG.replace(
        "CURRENT_PROJECT_VERSION = 208", "CURRENT_PROJECT_VERSION = 301"
    )


def test_build_rejects_non_numbers(config):
    assert bump("build", str(config), "abc") == 2
    assert config.read_text() == XCCONFIG


def test_missing_file_fails(tmp_path):
    with pytest.raises(FileNotFoundError):
        bump("build", str(tmp_path / "missing.xcconfig"), "1")
