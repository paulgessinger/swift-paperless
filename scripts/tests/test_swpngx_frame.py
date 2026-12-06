"""`swpngx frame` on synthetic screenshots and device frames."""

import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy
import pytest
from PIL import Image, ImageDraw, ImageFont

from swpngx import frame as frame_mod
from swpngx.frame import (
    Config,
    DeviceConfig,
    Point,
    ScreenConfig,
    ScreenStyle,
    collect_input_files,
    color_as_rgb,
    drop_shadow,
    get_device_name,
    get_language,
    load_config,
    make_shadow,
    normalize_output_locale,
    round_rect,
    should_process_file,
)

FRAME_SIZE = (120, 220)
SCREEN_SIZE = (100, 200)
BACKGROUND = (240, 240, 240, 255)
SCREEN_COLOR = (255, 0, 0, 255)
BEZEL_COLOR = (0, 0, 0, 255)

DEVICES_TOML = """
frames_dir = "frames"

[[device]]
id = "Phone"
simulator_name = "Phone Sim"
asc_display_type = "IPHONE_67"
bezel_pack = "pack"
bezel = "phone.png"
target_size = [100, 200]
offset = [10, 10]
post_margin = 10
mask_corner_radius = 5
mask_margin = 0
shadow_blur = 0

[[device]]
id = "Duo"
simulator_name = "Duo Sim"
asc_display_type = "IPHONE_DUO"
"""

FRAMES_TOML = """
input_folder = "input"
output_folder = "output"
string_catalog = "Screenshots.xcstrings"
font_file = "font.ttf"
devices = "devices.toml"

[[screens]]
[screens.style]
background_color = "#f0f0f0"
text_color = "#0000ff"
text_offset = [2, 2]
text_size = 10
shadow_color = "#000000"

[[screens]]
screen_pattern = "01_documents"
title_key = "documentView"
"""


def write_catalog(path: Path, values: dict[str, dict[str, str]]) -> None:
    strings = {
        key: {
            "extractionState": "manual",
            "localizations": {
                lang: {"stringUnit": {"state": "translated", "value": value}}
                for lang, value in langs.items()
            },
        }
        for key, langs in values.items()
    }
    path.write_text(json.dumps({"sourceLanguage": "en", "strings": strings}))


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    """A frames.toml setup with one bezel device, one font and one catalog."""
    (tmp_path / "frames.toml").write_text(FRAMES_TOML)
    (tmp_path / "devices.toml").write_text(DEVICES_TOML)

    # Opaque bezel ring around a transparent screen hole.
    bezel = Image.new("RGBA", FRAME_SIZE, BEZEL_COLOR)
    ImageDraw.Draw(bezel).rectangle([10, 10, 109, 209], fill=(0, 0, 0, 0))
    (tmp_path / "frames").mkdir()
    bezel.save(tmp_path / "frames" / "phone.png")

    font = ImageFont.load_default(size=10)
    (tmp_path / "font.ttf").write_bytes(font.path.getvalue())

    write_catalog(
        tmp_path / "Screenshots.xcstrings",
        {"documentView": {"en": "Documents", "de": "Dokumente", "da": "Dokumenter"}},
    )
    return tmp_path


def add_screenshot(repo: Path, locale: str, name: str) -> Path:
    path = repo / "input" / locale / f"{name}.png"
    path.parent.mkdir(parents=True, exist_ok=True)
    # Half size: frame() scales it up to target_size.
    Image.new("RGBA", (50, 100), SCREEN_COLOR).save(path)
    return path


def loaded_config(repo: Path) -> Config:
    config = load_config(repo / "frames.toml")
    config.load_frames(repo)
    return config


def titles(repo: Path) -> dict[str, dict[str, str]]:
    return frame_mod.load_string_catalog(
        (repo / "Screenshots.xcstrings").read_text()
    ).as_dict()


# ---------------------------------------------------------------------------
# Config


def test_load_config_takes_bezel_devices_from_devices_file(repo):
    config = load_config(repo / "frames.toml")
    assert [device.name for device in config.devices] == ["Phone"]
    phone = config["Phone"]
    assert phone.frame_path == Path("frames/phone.png")
    assert tuple(phone.target_size) == SCREEN_SIZE
    assert (phone.offset.x, phone.offset.y) == (10, 10)
    assert phone.post_margin == 10
    assert phone.shadow_blur == 0
    with pytest.raises(KeyError):
        config["Duo"]


def test_load_config_accepts_inline_device_list(tmp_path):
    (tmp_path / "frames.toml").write_text(
        """
input_folder = "in"
output_folder = "out"
font_file = "font.ttf"
screens = []

[[devices]]
name = "Legacy"
frame = "legacy.png"
target_size = [10, 20]
mask_corner_radius = 1
mask_margin = 0
"""
    )
    config = load_config(tmp_path / "frames.toml")
    assert config["Legacy"].frame_path == Path("legacy.png")
    assert tuple(config["Legacy"].offset) == (0, 0)
    assert config.string_catalog == Path("Screenshots.xcstrings")


def test_load_config_rejects_other_device_values(tmp_path):
    (tmp_path / "frames.toml").write_text(
        'devices = 3\ninput_folder = "in"\noutput_folder = "out"\n'
        'font_file = "f.ttf"\nscreens = []\n'
    )
    with pytest.raises(ValueError, match="devices"):
        load_config(tmp_path / "frames.toml")


def test_load_frames_requires_frame_images(repo):
    (repo / "frames" / "phone.png").unlink()
    config = load_config(repo / "frames.toml")
    with pytest.raises(FileNotFoundError, match="phone.png"):
        config.load_frames(repo)


def test_load_frames_converts_to_rgba(repo):
    config = loaded_config(repo)
    assert config["Phone"].frame.mode == "RGBA"
    assert config["Phone"].frame.size == FRAME_SIZE


def test_repository_frames_config_loads():
    repo_root = Path(__file__).resolve().parents[2]
    config = load_config(repo_root / "frames.toml")
    assert config.devices
    assert all(device.frame_path.suffix == ".png" for device in config.devices)


def test_screen_config_merges_matching_screens_in_order():
    config = Config(
        devices=[],
        input_folder=Path("in"),
        output_folder=Path("out"),
        font_file=Path("f.ttf"),
        screens=[
            ScreenConfig(style=ScreenStyle(background_color="#111111", text_size=50)),
            ScreenConfig(
                screen_pattern="02_",
                title_key="second",
                style=ScreenStyle(text_size=70, text_hyphenate=False),
            ),
            ScreenConfig(device_pattern="iPad", title_key="ipad"),
        ],
    )
    screen, style = config.load_screen_config("iPhone", Path("iPhone-02_tags.png"))
    assert screen.title_key == "second"
    assert style.background_color == "#111111"
    assert style.text_size == 70
    assert style.text_hyphenate is False

    screen, style = config.load_screen_config("iPhone", Path("iPhone-01_docs.png"))
    assert screen.title_key is None
    assert style.text_size == 50
    assert style.text_hyphenate is True


def test_screen_style_defaults():
    style = ScreenStyle()
    assert style.background_color == "#FFFFFF"
    assert style.text_color == "#000000"
    assert tuple(style.text_offset) == (0, 0)
    assert style.text_size == 100
    assert style.text_max_width is None
    assert style.text_margin == 60
    assert style.font_spacing == 10
    assert style.shadow_color == "#000000"
    assert style.merged(None) is style


@pytest.mark.xfail(
    strict=True,
    reason="ScreenStyle falls back with `or`, so an explicit 0 becomes the default",
)
def test_screen_style_keeps_explicit_zero_spacing():
    assert ScreenStyle(font_spacing=0).font_spacing == 0


def test_point_arithmetic():
    point = Point((1, 2)) + Point((10, 20))
    assert (point.x, point.y) == (11, 22)
    assert list(point) == [11, 22]
    assert point[1] == 22
    assert len(point) == 2


# ---------------------------------------------------------------------------
# Input files and locales


def test_should_process_file():
    assert should_process_file(Path("en-US/iPhone-01_docs.png"))
    assert should_process_file(Path("en-US/iPhone-01_docs.PNG"))
    assert not should_process_file(Path("en-US/iPhone-01_docs.jpg"))
    assert not should_process_file(Path("en-US/iPhone-01_docs-framed.png"))
    assert not should_process_file(Path("store/frames/bezel.png"))


def test_collect_input_files_walks_directories_and_filters(tmp_path):
    for name in [
        "en-US/b.png",
        "en-US/a.png",
        "de-DE/a-framed.png",
        "frames/bezel.png",
        "notes.txt",
    ]:
        (tmp_path / name).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / name).touch()
    single = tmp_path / "single.png"
    single.touch()
    skipped = tmp_path / "single.jpg"
    skipped.touch()

    files = collect_input_files([tmp_path / "en-US", tmp_path, single, skipped])
    relative = [path.relative_to(tmp_path).as_posix() for path in files]
    assert relative == sorted(relative)
    assert set(relative) == {"en-US/a.png", "en-US/b.png", "single.png"}


@pytest.mark.parametrize(
    ("stem", "device"),
    [
        ("iPhone_16_Pro-01_documents", "iPhone_16_Pro"),
        ("iPad_Pro_13-inch-02_filter_tags", "iPad_Pro_13-inch"),
        ("legacy-name-shot", "legacy-name"),
    ],
)
def test_get_device_name(stem, device):
    assert get_device_name(stem) == device


def test_get_language():
    assert get_language(Path("store/screenshots/de-DE/x.png")) == "de-DE"


@pytest.mark.parametrize(
    ("locale", "output"),
    [
        ("en-US", "en-US"),
        ("en_US", "en-US"),
        ("de-DE", "de-DE"),
        ("da-DK", "da"),
        ("pl-PL", "pl"),
        ("it-IT", "it"),
        ("nb-NO", "no"),
        ("iw", "he"),
        ("zh-TW", "zh-Hant"),
        ("zh-CN", "zh-Hans"),
    ],
)
def test_normalize_output_locale(locale, output):
    assert normalize_output_locale(locale) == output


def test_normalize_output_locale_rejects_unknown():
    with pytest.raises(ValueError, match="xx-YY"):
        normalize_output_locale("xx-YY")


# ---------------------------------------------------------------------------
# Drawing helpers


def test_color_as_rgb():
    assert color_as_rgb("#ff8000") == (255, 128, 0)
    assert color_as_rgb("0a0B0c") == (10, 11, 12)


def test_round_rect_leaves_corners_open():
    image = Image.new("L", (101, 101), 0)
    round_rect(0, 0, 100, 100, 20, ImageDraw.Draw(image), fill=255)
    assert image.getpixel((50, 50)) == 255
    assert image.getpixel((50, 0)) == 255
    assert image.getpixel((0, 50)) == 255
    assert image.getpixel((0, 0)) == 0
    assert image.getpixel((100, 100)) == 0


def test_make_shadow_recolors_and_keeps_alpha():
    image = Image.new("RGBA", (4, 4), (0, 0, 0, 0))
    image.putpixel((1, 1), (10, 20, 30, 200))
    shadow = make_shadow(image, 0, "#ff0000")
    assert shadow.getpixel((1, 1)) == (255, 0, 0, 200)
    assert shadow.getpixel((0, 0))[3] == 0


def test_drop_shadow_spreads_outside_the_image():
    image = Image.new("RGBA", (40, 40), (0, 0, 0, 0))
    ImageDraw.Draw(image).rectangle([15, 15, 24, 24], fill=(0, 255, 0, 255))
    result = drop_shadow(image, 3, "#000000", debug=False)
    assert result.size == image.size
    assert result.getpixel((20, 20)) == (0, 255, 0, 255)
    # Blurred shadow next to the shape, nothing far away.
    assert result.getpixel((13, 20))[3] > 0
    assert result.getpixel((0, 0))[3] == 0


def test_drop_shadow_debug_overlays_red():
    image = Image.new("RGBA", (10, 10), (0, 0, 0, 0))
    image.putpixel((5, 5), (0, 255, 0, 255))
    result = drop_shadow(image, 0, "#000000", debug=True)
    assert result.getpixel((5, 5)) == (255, 0, 0, 255)


# ---------------------------------------------------------------------------
# frame()


def test_frame_writes_framed_screenshot(repo):
    shot = add_screenshot(repo, "de-DE", "Phone-02_filter")
    out = repo / "output"
    frame_mod.frame(shot, loaded_config(repo), out, titles(repo), repo / "font.ttf")

    framed = out / "de-DE" / "Phone-02_filter-framed.png"
    image = Image.open(framed)
    assert image.size == SCREEN_SIZE
    assert image.mode == "RGBA"
    # Frame scaled to 80 px wide (post_margin 10), centred: 146 px tall at y=27.
    assert image.getpixel((2, 2)) == BACKGROUND
    assert image.getpixel((50, 100)) == SCREEN_COLOR
    assert image.getpixel((12, 100)) == BEZEL_COLOR
    # No title on this screen.
    top = numpy.asarray(image.crop((0, 0, 100, 25))).reshape(-1, 4)
    assert {tuple(pixel) for pixel in top} == {BACKGROUND}


def test_frame_draws_localized_title(repo):
    shot = add_screenshot(repo, "da-DK", "Phone-01_documents")
    out = repo / "output"
    frame_mod.frame(shot, loaded_config(repo), out, titles(repo), repo / "font.ttf")

    image = Image.open(out / "da" / "Phone-01_documents-framed.png")
    top = numpy.asarray(image.crop((0, 0, 100, 25))).reshape(-1, 4).astype(int)
    assert ((top[:, 2] - top[:, 0]) > 100).any()


def test_frame_requires_title_translation(repo):
    shot = add_screenshot(repo, "fr-FR", "Phone-01_documents")
    with pytest.raises(KeyError, match="documentView:fr"):
        frame_mod.frame(
            shot, loaded_config(repo), repo / "out", titles(repo), repo / "font.ttf"
        )


def test_frame_requires_title_key(repo):
    shot = add_screenshot(repo, "en-US", "Phone-01_documents")
    with pytest.raises(KeyError, match="documentView"):
        frame_mod.frame(shot, loaded_config(repo), repo / "out", {}, repo / "font.ttf")


def test_frame_skips_unknown_devices(repo):
    shot = add_screenshot(repo, "en-US", "Duo-01_documents")
    frame_mod.frame(shot, loaded_config(repo), repo / "out", {}, repo / "font.ttf")
    assert not (repo / "out").exists()


@pytest.mark.xfail(
    strict=True,
    reason="DeviceConfig's `frame` alias also fills the `frame` image field with "
    "the path, so the not-loaded guard never fires (AttributeError instead)",
)
def test_frame_requires_loaded_frame(repo):
    shot = add_screenshot(repo, "en-US", "Phone-02_filter")
    config = load_config(repo / "frames.toml")
    with pytest.raises(ValueError, match="not loaded"):
        frame_mod.frame(shot, config, repo / "out", {}, repo / "font.ttf")


def test_main_frames_all_inputs(repo, monkeypatch):
    monkeypatch.chdir(repo)
    add_screenshot(repo, "en-US", "Phone-01_documents")
    add_screenshot(repo, "de-DE", "Phone-02_filter")
    frame_mod.main(repo / "frames.toml", jobs=1)
    assert (repo / "output/en-US/Phone-01_documents-framed.png").is_file()
    assert (repo / "output/de-DE/Phone-02_filter-framed.png").is_file()


def test_main_with_workers(repo, monkeypatch):
    # Threads instead of processes: same initializer contract, no fork.
    monkeypatch.chdir(repo)
    monkeypatch.setattr(frame_mod, "ProcessPoolExecutor", ThreadPoolExecutor)
    for name in ("_FRAME_CONFIG", "_STRING_TITLES", "_FONT_FILE", "_OUTPUT_DIR"):
        monkeypatch.setattr(frame_mod, name, None)
    add_screenshot(repo, "en-US", "Phone-01_documents")
    add_screenshot(repo, "en-US", "Phone-02_filter")
    frame_mod.main(repo / "frames.toml", jobs=2)
    assert sorted(p.name for p in (repo / "output/en-US").iterdir()) == [
        "Phone-01_documents-framed.png",
        "Phone-02_filter-framed.png",
    ]


def test_frame_worker_requires_initialization(monkeypatch):
    monkeypatch.setattr(frame_mod, "_FRAME_CONFIG", None)
    with pytest.raises(RuntimeError):
        frame_mod.frame_worker(Path("x.png"))


def test_main_without_screenshots(repo, monkeypatch):
    monkeypatch.chdir(repo)
    frame_mod.main(repo / "frames.toml", jobs=1)
    assert (repo / "output").is_dir()
    assert not any((repo / "output").iterdir())


def test_main_requires_string_catalog(repo, monkeypatch):
    import typer

    monkeypatch.chdir(repo)
    (repo / "Screenshots.xcstrings").unlink()
    with pytest.raises(typer.Exit):
        frame_mod.main(repo / "frames.toml", jobs=1)
