"""Offline tests for validate_links.py: requests.get is always stubbed."""

from pathlib import Path
from types import SimpleNamespace

import pytest
import requests
from typer.testing import CliRunner

import validate_links

REPO = Path(__file__).resolve().parents[2]
LINKS = (
    REPO
    / "AppShared"
    / "Sources"
    / "AppShared"
    / "Utilities"
    / "DocumentationLinks.swift"
)

SWIFT = """\
public struct DocumentationLinks {
  public static let baseUrl = URL(string: "https://swift-paperless.app")!
  public static let forbidden = Self.baseUrl.appending(path: "common_issues/forbidden")
  public static let oidc = Self.baseUrl.appending(path:  "oidc")
}
"""


@pytest.fixture
def links_file(tmp_path: Path) -> Path:
    path = tmp_path / "DocumentationLinks.swift"
    path.write_text(SWIFT)
    return path


@pytest.fixture
def get(monkeypatch: pytest.MonkeyPatch):
    """Stubs requests.get; maps URL -> status code or exception, default 200."""
    responses: dict[str, int | Exception] = {}
    requested: list[str] = []

    def fake_get(url: str, *args, **kwargs):
        requested.append(url)
        result = responses.get(url, 200)
        if isinstance(result, Exception):
            raise result
        return SimpleNamespace(status_code=result)

    monkeypatch.setattr(validate_links.requests, "get", fake_get)
    return SimpleNamespace(responses=responses, requested=requested)


def test_extracts_base_url_and_relative_paths(links_file: Path) -> None:
    assert validate_links.extract_links(str(links_file), None) == [
        "https://swift-paperless.app",
        "https://swift-paperless.app/common_issues/forbidden",
        "https://swift-paperless.app/oidc",
    ]


def test_base_url_override_replaces_the_one_in_the_file(links_file: Path) -> None:
    assert validate_links.extract_links(str(links_file), "http://localhost:8000") == [
        "http://localhost:8000",
        "http://localhost:8000/common_issues/forbidden",
        "http://localhost:8000/oidc",
    ]


def test_file_without_base_url_exits(tmp_path: Path, capsys) -> None:
    path = tmp_path / "Links.swift"
    path.write_text('let x = base.appending(path: "oidc")\n')
    with pytest.raises(SystemExit) as exit:
        validate_links.extract_links(str(path), "https://example.com")
    assert exit.value.code == 1
    assert "No base URL" in capsys.readouterr().out


def test_extracts_every_link_from_the_committed_file() -> None:
    urls = validate_links.extract_links(str(LINKS), None)
    assert urls[0] == "https://swift-paperless.app"
    assert "https://swift-paperless.app/oidc" in urls
    assert "https://swift-paperless.app/release_notes/" in urls


@pytest.mark.xfail(
    strict=True,
    reason="the .appending(path:) regex misses calls wrapped onto the next line, "
    "e.g. localNetworkDenied in DocumentationLinks.swift",
)
def test_extracts_wrapped_appending_calls() -> None:
    urls = validate_links.extract_links(str(LINKS), None)
    assert "https://swift-paperless.app/common_issues/local-network-denied" in urls
    assert len(urls) == 1 + LINKS.read_text().count(".appending(")


def test_all_ok_urls_pass(get, capsys) -> None:
    validate_links.validate_urls(["https://a.example", "https://b.example"])
    assert get.requested == ["https://a.example", "https://b.example"]
    out = capsys.readouterr().out
    assert "✅ https://a.example" in out and "✅ https://b.example" in out


def test_non_200_fails_after_checking_every_url(get, capsys) -> None:
    get.responses["https://a.example"] = 404
    with pytest.raises(SystemExit) as exit:
        validate_links.validate_urls(["https://a.example", "https://b.example"])
    assert exit.value.code == 1
    assert get.requested == ["https://a.example", "https://b.example"]
    out = capsys.readouterr().out
    assert "❌ https://a.example returned status code 404" in out
    assert "✅ https://b.example" in out


def test_request_exception_fails(get, capsys) -> None:
    get.responses["https://a.example"] = requests.ConnectionError("refused")
    with pytest.raises(SystemExit):
        validate_links.validate_urls(["https://a.example"])
    assert "❌ https://a.example failed with error: refused" in capsys.readouterr().out


def test_cli_succeeds_when_every_link_resolves(get, links_file: Path) -> None:
    result = CliRunner().invoke(validate_links.app, ["--links-file", str(links_file)])
    assert result.exit_code == 0, result.output
    assert len(get.requested) == 3


def test_cli_fails_on_a_broken_link(get, links_file: Path) -> None:
    get.responses["https://example.com/oidc"] = 500
    result = CliRunner().invoke(
        validate_links.app,
        ["--links-file", str(links_file), "--base-url", "https://example.com"],
    )
    assert result.exit_code == 1
    assert "https://example.com/oidc returned status code 500" in result.output


def test_cli_missing_links_file(get, tmp_path: Path) -> None:
    result = CliRunner().invoke(
        validate_links.app, ["--links-file", str(tmp_path / "missing.swift")]
    )
    assert result.exit_code == 1
    assert "Could not find" in result.output
    assert get.requested == []


@pytest.mark.xfail(
    strict=True,
    reason="the default --links-file still points at swift-paperless/Utilities/, "
    "but DocumentationLinks.swift moved to AppShared",
)
def test_cli_default_links_file_exists(get) -> None:
    result = CliRunner().invoke(validate_links.app, [])
    assert result.exit_code == 0, result.output
