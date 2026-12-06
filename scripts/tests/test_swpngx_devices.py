"""screenshot_devices.toml parsing and `swpngx devices check/migrate-prefix`."""

from pathlib import Path

import pydantic
import pytest
import typer
from rich.console import Console

from swpngx import devices_cli
from swpngx.devices_config import (
    device_by_id,
    load_screenshot_devices,
    resolve_devices_path,
)

REPO = Path(__file__).resolve().parents[2]

DEVICES_TOML = """
frames_dir = "frames"

[[device]]
id = "iPad_Pro_13_M5"
simulator_name = "iPad Pro 13-inch"
asc_display_type = "IPAD_PRO_3GEN_129"
bezel_pack = "ipad"
bezel = "ipad.png"
target_size = [20, 30]
offset = [1, 2]
mask_corner_radius = 1
mask_margin = 0

[[device]]
id = "Duo"
simulator_name = "iPhone Duo"
asc_display_type = "IPHONE_DUO"
"""

FRAMES_TOML = """
input_folder = "shots"
output_folder = "shots/framed"
font_file = "font.ttf"
devices = "devices.toml"
screens = []
"""

SCREENSHOTS_TOML = """
[[simulators]]
device = "iPad_Pro_13_M5"
udid = "A"

[[simulators]]
device = "Duo"
udid = "B"
"""


# ---------------------------------------------------------------------------
# devices_config


def test_load_devices(tmp_path):
    path = tmp_path / "devices.toml"
    path.write_text(DEVICES_TOML)
    devices = load_screenshot_devices(path)
    assert devices.frames_dir == Path("frames")
    ipad, duo = devices.devices
    assert ipad.name == ipad.id == "iPad_Pro_13_M5"
    assert ipad.has_bezel
    assert ipad.frame_path == Path("frames/ipad.png")
    assert ipad.target_size == (20, 30)
    assert ipad.offset == (1, 2)
    assert ipad.post_offset == (0, 0)
    assert ipad.shadow_blur == 30
    assert not duo.has_bezel
    assert duo.target_size is None


def test_load_devices_defaults(tmp_path):
    path = tmp_path / "devices.toml"
    path.write_text("")
    devices = load_screenshot_devices(path)
    assert devices.devices == []
    assert devices.frames_dir == Path("store/screenshots/frames")


def test_load_devices_rejects_unknown_keys(tmp_path):
    path = tmp_path / "devices.toml"
    path.write_text('typo = 1\nother = "x"\n')
    with pytest.raises(ValueError, match="other, typo"):
        load_screenshot_devices(path)


def test_load_devices_requires_fields(tmp_path):
    path = tmp_path / "devices.toml"
    path.write_text('[[device]]\nid = "x"\n')
    with pytest.raises(pydantic.ValidationError):
        load_screenshot_devices(path)


def test_device_by_id(tmp_path):
    path = tmp_path / "devices.toml"
    path.write_text(DEVICES_TOML)
    devices = load_screenshot_devices(path)
    assert device_by_id(devices, "Duo").simulator_name == "iPhone Duo"
    with pytest.raises(KeyError, match="iPad_Pro_13_M5, Duo"):
        device_by_id(devices, "Nope")


def test_resolve_devices_path(tmp_path):
    frames = tmp_path / "frames.toml"
    frames.write_text('devices = "sub/devices.toml"\n')
    assert resolve_devices_path(frames) == (tmp_path / "sub/devices.toml").resolve()
    explicit = tmp_path / "explicit.toml"
    assert resolve_devices_path(frames, explicit) == explicit.resolve()
    frames.write_text("")
    assert resolve_devices_path(frames) == tmp_path / "screenshot_devices.toml"


def test_repository_devices_file():
    devices = load_screenshot_devices(resolve_devices_path(REPO / "frames.toml"))
    ids = [device.id for device in devices.devices]
    assert len(ids) == len(set(ids))
    for device in devices.devices:
        if device.has_bezel:
            assert device.bezel_pack
            assert device.target_size and device.offset
            assert device.mask_corner_radius is not None
            assert device.mask_margin is not None


# ---------------------------------------------------------------------------
# devices_cli


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    (tmp_path / "frames.toml").write_text(FRAMES_TOML)
    (tmp_path / "devices.toml").write_text(DEVICES_TOML)
    (tmp_path / "screenshots.toml").write_text(SCREENSHOTS_TOML)
    (tmp_path / "frames").mkdir()
    (tmp_path / "frames" / "ipad.png").touch()
    return tmp_path


def touch(repo: Path, *names: str) -> None:
    for name in names:
        path = repo / "shots" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()


def check(repo: Path) -> None:
    devices_cli.check_devices(
        frames_config=repo / "frames.toml",
        devices_config=None,
        screenshots_config=repo / "screenshots.toml",
    )


def test_collect_screenshot_prefixes(tmp_path):
    for name in [
        "en-US/iPhone-01_docs.png",
        "de-DE/iPhone-02_tags.png",
        "en-US/iPad-01_docs.png",
        "en-US/iPad-01_docs-framed.png",
        "framed/en-US/Other-01_x.png",
        "frames/Bezel-01_x.png",
        "en-US/notes.txt",
    ]:
        (tmp_path / name).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / name).touch()
    prefixes = devices_cli.collect_screenshot_prefixes(tmp_path)
    assert sorted(prefixes) == ["iPad", "iPhone"]
    assert len(prefixes["iPhone"]) == 2
    assert devices_cli.collect_screenshot_prefixes(tmp_path / "missing") == {}


def test_check_devices_passes_when_aligned(repo):
    touch(repo, "en-US/iPad_Pro_13_M5-01_docs.png", "en-US/Duo-01_docs.png")
    check(repo)


def test_check_devices_reports_issues(repo, capsys, monkeypatch):
    # Wide enough that no message wraps around the log's source column.
    monkeypatch.setattr(devices_cli, "console", Console(width=1000))
    (repo / "frames" / "ipad.png").unlink()
    (repo / "screenshots.toml").write_text(SCREENSHOTS_TOML.split("[[simulators]]")[1])
    touch(repo, "en-US/iPad_Pro_13-inch-01_docs.png", "en-US/Stray-01_x.png")
    with pytest.raises(typer.Exit) as exit_info:
        check(repo)
    assert exit_info.value.exit_code == 1
    out = " ".join(capsys.readouterr().out.split())
    assert "frames download --pack ipad" in out
    assert 'device = "Duo"' in out
    assert "migrate-prefix" in out
    assert "Duo: no screenshots" in out
    assert "Unknown screenshot prefix 'Stray'" in out


def test_migrate_prefix_renames_legacy_files(repo):
    touch(repo, "en-US/iPad_Pro_13-inch-01_docs.png", "de-DE/iPad_Pro_13-inch-02_x.png")
    devices_cli.migrate_prefix(repo / "frames.toml", None, dry_run=False)
    assert (repo / "shots/en-US/iPad_Pro_13_M5-01_docs.png").is_file()
    assert (repo / "shots/de-DE/iPad_Pro_13_M5-02_x.png").is_file()
    assert not (repo / "shots/en-US/iPad_Pro_13-inch-01_docs.png").exists()


def test_migrate_prefix_dry_run_changes_nothing(repo):
    touch(repo, "en-US/iPad_Pro_13-inch-01_docs.png")
    devices_cli.migrate_prefix(repo / "frames.toml", None, dry_run=True)
    assert (repo / "shots/en-US/iPad_Pro_13-inch-01_docs.png").is_file()
    assert not (repo / "shots/en-US/iPad_Pro_13_M5-01_docs.png").exists()


def test_migrate_prefix_refuses_to_overwrite(repo):
    touch(
        repo,
        "en-US/iPad_Pro_13-inch-01_docs.png",
        "en-US/iPad_Pro_13_M5-01_docs.png",
    )
    with pytest.raises(typer.Exit):
        devices_cli.migrate_prefix(repo / "frames.toml", None, dry_run=False)
    assert (repo / "shots/en-US/iPad_Pro_13-inch-01_docs.png").is_file()


def test_migrate_prefix_without_legacy_files(repo):
    touch(repo, "en-US/iPad_Pro_13_M5-01_docs.png")
    devices_cli.migrate_prefix(repo / "frames.toml", None, dry_run=False)
    assert (repo / "shots/en-US/iPad_Pro_13_M5-01_docs.png").is_file()
