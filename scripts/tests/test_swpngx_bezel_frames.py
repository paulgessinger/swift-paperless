"""`swpngx frames download` with hdiutil and the Apple download faked."""

import subprocess
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import pytest
import typer

from swpngx import bezel_frames

REPO = Path(__file__).resolve().parents[2]

DEVICES_TOML = """
frames_dir = "frames"

[[device]]
id = "Phone"
simulator_name = "Phone"
asc_display_type = "IPHONE_67"
bezel_pack = "phones"
bezel = "iPhone 17 Pro Max - Silver - Portrait.png"
target_size = [1, 1]
offset = [0, 0]
mask_corner_radius = 0
mask_margin = 0

[[device]]
id = "Tablet"
simulator_name = "Tablet"
asc_display_type = "IPAD_PRO_3GEN_129"
bezel_pack = "tablets"
bezel = "iPad Pro - Portrait.png"
target_size = [1, 1]
offset = [0, 0]
mask_corner_radius = 0
mask_margin = 0

[[device]]
id = "Duo"
simulator_name = "Duo"
asc_display_type = "IPHONE_DUO"
"""

PACKS_TOML = """
[phones]
url = "https://bezels.invalid/phones.dmg"
filename = "phones.dmg"

[tablets]
url = "https://bezels.invalid/tablets.dmg"
filename = "tablets.dmg"
"""


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    (tmp_path / "frames.toml").write_text('devices = "devices.toml"\n')
    (tmp_path / "devices.toml").write_text(DEVICES_TOML)
    (tmp_path / "packs.toml").write_text(PACKS_TOML)
    return tmp_path


@pytest.fixture
def mounted(tmp_path: Path):
    """Fake hdiutil: each DMG 'mounts' as a directory of bezel PNGs."""
    volume = tmp_path / "Volumes" / "Bezels"
    pngs = volume / "PNG" / "sub"
    pngs.mkdir(parents=True)
    (pngs / "iPhone 17 Pro Max - Silver - Portrait.png").write_bytes(b"phone")
    (pngs / "iPad Pro - Portrait.png").write_bytes(b"tablet")
    background = volume / "PNG" / ".DropDMGBackground"
    background.mkdir()
    (background / "iPad Pro - Portrait.png").write_bytes(b"background")

    with (
        mock.patch.object(bezel_frames, "sys", SimpleNamespace(platform="darwin")),
        mock.patch.object(bezel_frames, "mount_dmg", return_value=volume) as mount,
        mock.patch.object(bezel_frames, "detach_dmg") as detach,
    ):
        yield SimpleNamespace(volume=volume, mount=mount, detach=detach)


def download(repo: Path, **kwargs) -> None:
    options = dict(
        cache_dir=repo / "cache",
        dmg_path=None,
        dmg_dir=None,
        pack=None,
        force_download=False,
    )
    options.update(kwargs)
    bezel_frames.download_frames(repo / "frames.toml", repo / "packs.toml", **options)


def test_load_bezel_packs(repo):
    packs = bezel_frames.load_bezel_packs(repo / "packs.toml")
    assert packs["phones"].filename == "phones.dmg"


def test_repository_bezel_packs_cover_devices():
    packs = bezel_frames.load_bezel_packs(REPO / "bezel_packs.toml")
    devices = bezel_frames.parse_devices_with_packs(REPO / "frames.toml")
    assert devices
    assert {pack for _, pack in devices} <= set(packs)


def test_parse_devices_and_group_by_pack(repo):
    devices = bezel_frames.parse_devices_with_packs(repo / "frames.toml")
    assert [(device.name, pack) for device, pack in devices] == [
        ("Phone", "phones"),
        ("Tablet", "tablets"),
    ]
    grouped = bezel_frames.packs_for_devices(devices + devices[:1])
    assert [d.name for d in grouped["phones"]] == ["Phone", "Phone"]


def test_default_cache_dir():
    with mock.patch.object(bezel_frames, "sys", SimpleNamespace(platform="linux")):
        assert bezel_frames.default_cache_dir() == bezel_frames.FALLBACK_CACHE_DIR
    with mock.patch.object(bezel_frames, "sys", SimpleNamespace(platform="darwin")):
        assert bezel_frames.default_cache_dir() == bezel_frames.DEFAULT_CACHE_DIR


def test_index_and_find_bezel_png(tmp_path):
    (tmp_path / "a").mkdir()
    (tmp_path / "a" / "iPhone 17 - Black - Portrait.png").touch()
    (tmp_path / "a" / "iPhone 17 - Black - Landscape.png").touch()
    (tmp_path / ".DropDMGBackground").mkdir()
    (tmp_path / ".DropDMGBackground" / "bg.png").touch()
    index = bezel_frames.index_bezel_pngs(tmp_path)
    assert sorted(index) == [
        "iPhone 17 - Black - Landscape.png",
        "iPhone 17 - Black - Portrait.png",
    ]
    exact = bezel_frames.find_bezel_png(index, "iPhone 17 - Black - Portrait.png")
    assert exact.name == "iPhone 17 - Black - Portrait.png"
    # A unique stem match covers a renamed extension or prefix.
    assert bezel_frames.find_bezel_png(index, "Portrait.png").name.endswith(
        "Portrait.png"
    )
    assert bezel_frames.find_bezel_png(index, "Black.png") is None
    assert bezel_frames.find_bezel_png(index, "Nothing.png") is None


def test_suggest_similar_ranks_by_shared_words():
    index = {
        "iPhone 17 - Black - Portrait.png": Path("x"),
        "iPhone 17 - Silver - Landscape.png": Path("y"),
        "iPad Air.png": Path("z"),
    }
    suggestions = bezel_frames.suggest_similar(
        index, "iPhone 17 - Black - Landscape.png"
    )
    assert suggestions[:2] == [
        "iPhone 17 - Silver - Landscape.png",
        "iPhone 17 - Black - Portrait.png",
    ]
    assert "iPad Air.png" not in suggestions


def test_resolve_dmg_path_prefers_local_files(tmp_path):
    pack = bezel_frames.BezelPack(url="https://bezels.invalid/x.dmg", filename="x.dmg")
    local = tmp_path / "local.dmg"
    local.write_bytes(b"dmg")
    downloads = tmp_path / "Downloads"
    downloads.mkdir()
    (downloads / "x.dmg").write_bytes(b"dmg")
    cache = tmp_path / "cache"
    cache.mkdir()

    with mock.patch.object(bezel_frames, "download_dmg") as fetch:
        assert (
            bezel_frames.resolve_dmg_path(pack, "x", cache, local, downloads, False)
            == local.resolve()
        )
        assert (
            bezel_frames.resolve_dmg_path(pack, "x", cache, None, downloads, False)
            == (downloads / "x.dmg").resolve()
        )
        assert bezel_frames.resolve_dmg_path(pack, "x", cache, None, None, False) == (
            cache / "x.dmg"
        )
        fetch.assert_called_once_with(pack.url, cache / "x.dmg")

        fetch.reset_mock()
        (cache / "x.dmg").write_bytes(b"cached")
        bezel_frames.resolve_dmg_path(pack, "x", cache, None, None, False)
        fetch.assert_not_called()
        bezel_frames.resolve_dmg_path(pack, "x", cache, None, None, True)
        fetch.assert_called_once()
        assert not (cache / "x.dmg").exists()


def test_download_dmg_uses_cache(tmp_path):
    destination = tmp_path / "cache" / "x.dmg"

    def fake(url, path, reporthook=None):
        reporthook(50, 10, 1000)
        Path(path).write_bytes(b"dmg")

    with mock.patch.object(
        bezel_frames.urllib.request, "urlretrieve", side_effect=fake
    ) as fetch:
        bezel_frames.download_dmg("https://bezels.invalid/x.dmg", destination)
        bezel_frames.download_dmg("https://bezels.invalid/x.dmg", destination)
    assert destination.read_bytes() == b"dmg"
    fetch.assert_called_once()


def test_mount_dmg_parses_mount_point(tmp_path):
    output = (
        "/dev/disk4\tGUID_partition_scheme\t\n"
        "/dev/disk4s1\tApple_HFS\t/Volumes/Bezel iPhone 17\n"
    )
    result = subprocess.CompletedProcess([], 0, stdout=output, stderr="")
    with (
        mock.patch.object(bezel_frames, "sys", SimpleNamespace(platform="darwin")),
        mock.patch.object(bezel_frames.subprocess, "run", return_value=result) as run,
    ):
        mount = bezel_frames.mount_dmg(tmp_path / "x.dmg")
    assert mount == Path("/Volumes/Bezel iPhone 17")
    args, kwargs = run.call_args
    assert args[0][:2] == ["hdiutil", "attach"]
    # The DMG's licence prompt is accepted on stdin.
    assert kwargs["input"] == bezel_frames.APPLE_BEZEL_LICENSE_ACK


@pytest.mark.parametrize(
    "result",
    [
        subprocess.CompletedProcess([], 1, stdout="", stderr="boom"),
        subprocess.CompletedProcess([], 0, stdout="/dev/disk4\tGUID\n", stderr=""),
    ],
)
def test_mount_dmg_failures(tmp_path, result):
    with (
        mock.patch.object(bezel_frames, "sys", SimpleNamespace(platform="darwin")),
        mock.patch.object(bezel_frames.subprocess, "run", return_value=result),
        pytest.raises(typer.Exit),
    ):
        bezel_frames.mount_dmg(tmp_path / "x.dmg")


def test_mount_dmg_requires_macos(tmp_path):
    with (
        mock.patch.object(bezel_frames, "sys", SimpleNamespace(platform="linux")),
        mock.patch.object(bezel_frames.subprocess, "run") as run,
        pytest.raises(typer.Exit),
    ):
        bezel_frames.mount_dmg(tmp_path / "x.dmg")
    run.assert_not_called()


def test_detach_dmg(tmp_path):
    with mock.patch.object(bezel_frames.subprocess, "run") as run:
        bezel_frames.detach_dmg(tmp_path)
    assert run.call_args.args[0][:3] == ["hdiutil", "detach", str(tmp_path)]


def test_download_frames_installs_every_pack(repo, mounted):
    for name in ("phones.dmg", "tablets.dmg"):
        (repo / "cache").mkdir(exist_ok=True)
        (repo / "cache" / name).write_bytes(b"dmg")
    download(repo)
    frames = repo / "frames"
    assert (frames / "iPhone 17 Pro Max - Silver - Portrait.png").read_bytes() == (
        b"phone"
    )
    assert (frames / "iPad Pro - Portrait.png").read_bytes() == b"tablet"
    assert mounted.mount.call_count == 2
    assert mounted.detach.call_count == 2


def test_download_frames_single_pack_from_local_dmg(repo, mounted):
    local = repo / "phones-local.dmg"
    local.write_bytes(b"dmg")
    download(repo, pack="phones", dmg_path=local)
    mounted.mount.assert_called_once_with(local.resolve())
    assert (repo / "frames" / "iPhone 17 Pro Max - Silver - Portrait.png").is_file()
    assert not (repo / "frames" / "iPad Pro - Portrait.png").exists()


def test_download_frames_unknown_pack(repo, mounted):
    with pytest.raises(typer.Exit):
        download(repo, pack="watches")
    mounted.mount.assert_not_called()


def test_download_frames_pack_missing_from_packs_file(repo, mounted):
    (repo / "packs.toml").write_text(PACKS_TOML.split("[tablets]")[0])
    (repo / "cache").mkdir()
    (repo / "cache" / "phones.dmg").write_bytes(b"dmg")
    with pytest.raises(typer.Exit):
        download(repo)


def test_download_frames_missing_png_detaches(repo, mounted):
    (mounted.volume / "PNG" / "sub" / "iPad Pro - Portrait.png").unlink()
    (repo / "cache").mkdir()
    (repo / "cache" / "tablets.dmg").write_bytes(b"dmg")
    with pytest.raises(typer.Exit):
        download(repo, pack="tablets")
    mounted.detach.assert_called_once()


def test_download_frames_without_bezel_devices(repo, mounted):
    (repo / "devices.toml").write_text(
        '[[device]]\nid = "Duo"\nsimulator_name = "Duo"\nasc_display_type = "X"\n'
    )
    with pytest.raises(typer.Exit) as exit_info:
        download(repo)
    assert exit_info.value.exit_code == 0


def test_download_frames_requires_macos(repo):
    with (
        mock.patch.object(bezel_frames, "sys", SimpleNamespace(platform="linux")),
        pytest.raises(typer.Exit) as exit_info,
    ):
        download(repo)
    assert exit_info.value.exit_code == 1
