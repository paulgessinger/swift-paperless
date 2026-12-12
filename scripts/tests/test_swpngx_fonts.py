"""Framing font resolution and download; urlretrieve is faked."""

from pathlib import Path
from unittest import mock

import pytest
import typer

from swpngx import fonts

REPO = Path(__file__).resolve().parents[2]


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    (tmp_path / "frames.toml").write_text('font_file = "fonts/Frame.ttf"\n')
    (tmp_path / "fonts.toml").write_text(
        '[open_sans]\nurl = "https://fonts.invalid/OpenSans.ttf"\n'
        'path = "elsewhere/OpenSans.ttf"\n'
    )
    return tmp_path


@pytest.fixture
def urlretrieve():
    def fake(url, destination, reporthook=None):
        for block in range(101):
            reporthook(block, 10, 1000)
        Path(destination).write_bytes(b"font")

    with mock.patch.object(fonts.urllib.request, "urlretrieve", side_effect=fake) as m:
        yield m


def test_load_fonts_config(repo):
    specs = fonts.load_fonts_config(repo / "fonts.toml").fonts()
    assert specs["open_sans"].url == "https://fonts.invalid/OpenSans.ttf"
    assert specs["open_sans"].path == Path("elsewhere/OpenSans.ttf")


def test_repository_fonts_config():
    specs = fonts.load_fonts_config(REPO / "fonts.toml").fonts()
    target = fonts.resolve_font_path(REPO / "frames.toml")
    assert (REPO / specs["open_sans"].path).resolve() == target


def test_resolve_font_path(repo):
    assert (
        fonts.resolve_font_path(repo / "frames.toml")
        == (repo / "fonts/Frame.ttf").resolve()
    )
    (repo / "frames.toml").write_text("")
    with pytest.raises(ValueError, match="font_file"):
        fonts.resolve_font_path(repo / "frames.toml")


def test_ensure_framing_font_uses_existing_file(repo, urlretrieve):
    font = repo / "fonts/Frame.ttf"
    font.parent.mkdir()
    font.write_bytes(b"cached")
    assert fonts.ensure_framing_font(repo / "frames.toml") == font.resolve()
    urlretrieve.assert_not_called()


def test_ensure_framing_font_downloads_to_frames_path(repo, urlretrieve):
    path = fonts.ensure_framing_font(repo / "frames.toml")
    assert path == (repo / "fonts/Frame.ttf").resolve()
    assert path.read_bytes() == b"font"
    url, destination = urlretrieve.call_args.args
    assert url == "https://fonts.invalid/OpenSans.ttf"
    assert Path(destination).resolve() == path


def test_ensure_framing_font_needs_open_sans_entry(repo, urlretrieve):
    (repo / "fonts.toml").write_text("")
    with pytest.raises(FileNotFoundError, match="open_sans"):
        fonts.ensure_framing_font(repo / "frames.toml")


def test_download_font_respects_cache_and_force(tmp_path, urlretrieve):
    spec = fonts.FontSpec(url="https://fonts.invalid/x.ttf", path=tmp_path / "x.ttf")
    spec.path.write_bytes(b"old")
    assert fonts.download_font(spec) == spec.path.resolve()
    assert spec.path.read_bytes() == b"old"
    fonts.download_font(spec, force=True)
    assert spec.path.read_bytes() == b"font"


def test_download_fonts_command(repo, urlretrieve):
    fonts.download_fonts(repo / "fonts.toml", repo / "frames.toml", force=False)
    assert (repo / "fonts/Frame.ttf").read_bytes() == b"font"


def test_download_fonts_command_without_fonts(repo, urlretrieve):
    (repo / "fonts.toml").write_text("")
    with pytest.raises(typer.Exit):
        fonts.download_fonts(repo / "fonts.toml", repo / "frames.toml", force=False)
    urlretrieve.assert_not_called()
