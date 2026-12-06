"""`swpngx promo` with Playwright and ffmpeg faked; no browser is started."""

import tomllib
from pathlib import Path
from types import SimpleNamespace
from unittest import mock
from urllib.parse import parse_qs, urlparse

import pytest
import typer
from PIL import Image

from swpngx import promo

REPO = Path(__file__).resolve().parents[2]

CAPTURE_TOML = """
locales = ["en-US", "de-DE"]
output_dir = "captures"
bundle_id = "com.example"

[[simulators]]
device = "iPhone_18_Pro_Max"
udid = "A"

[build]
scheme = "app"
project = "app.xcodeproj"
app_name = "App"
"""

HEADLINES_TOML = """
[en-US]
video_end = "The end"
slides = [
  { line1 = "One", line2 = "in ", accent = "a.", sub = "s1" },
  { line1 = "Two", line2 = "", accent = "b.", sub = "s2" },
  { line1 = "Three", line2 = "", accent = "c.", sub = "s3" },
  { line1 = "Four", line2 = "", accent = "d.", sub = "s4" },
]

[de-DE]
video_end = "Ende"
slides = [
  { line1 = "Eins", line2 = "", accent = "a.", sub = "s1" },
  { line1 = "Zwei", line2 = "", accent = "b.", sub = "s2" },
  { line1 = "Drei", line2 = "", accent = "c.", sub = "s3" },
]
"""


class FakePage:
    def __init__(self, browser, scene_size=(300, 600), duration=0.1):
        self.browser = browser
        self.scene_size = scene_size
        self.duration = duration
        self.urls: list[str] = []
        self.viewports: list[dict] = []
        self.seeks: list[float] = []

    def goto(self, url):
        self.urls.append(url)

    def wait_for_load_state(self, state):
        pass

    def evaluate(self, script, arg=None):
        if script == "window.__scene":
            width, height = self.scene_size
            return {"width": width, "height": height, "duration": self.duration}
        if arg is not None:
            self.seeks.append(arg)
        return None

    def set_viewport_size(self, size):
        self.viewports.append(size)

    def screenshot(self, path=None, type=None, omit_background=False):
        image = Image.new("RGBA", (4, 8), (10, 20, 30, 0 if omit_background else 255))
        if path is None:
            return b"png"
        image.save(path)

    def close(self):
        pass


class FakeBrowser:
    def __init__(self):
        self.pages: list[FakePage] = []
        self.page_options: list[dict] = []

    def new_page(self, **options):
        self.page_options.append(options)
        page = FakePage(self)
        self.pages.append(page)
        return page

    def close(self):
        pass


@pytest.fixture
def browser():
    browser = FakeBrowser()
    playwright = SimpleNamespace(
        chromium=SimpleNamespace(launch=mock.Mock(return_value=browser))
    )
    context = mock.MagicMock()
    context.__enter__.return_value = playwright
    with mock.patch.object(promo, "sync_playwright", return_value=context):
        yield browser


@pytest.fixture
def repo(tmp_path, monkeypatch) -> Path:
    # promo resolves store/promo/... against the working directory.
    monkeypatch.chdir(tmp_path)
    (tmp_path / "screenshots.toml").write_text(CAPTURE_TOML)
    (tmp_path / "store/promo/scenes").mkdir(parents=True)
    (tmp_path / "store/promo/headlines.toml").write_text(HEADLINES_TOML)
    return tmp_path


def capture(repo: Path, locale: str, name: str, size=(100, 200)) -> Path:
    path = repo / "captures" / locale / name
    path.parent.mkdir(parents=True, exist_ok=True)
    Image.new("RGB", size, (200, 0, 0)).save(path)
    return path


def query_of(url: str) -> dict[str, str]:
    return {key: value[0] for key, value in parse_qs(urlparse(url).query).items()}


# ---------------------------------------------------------------------------
# Pure helpers


def test_canvas_query():
    assert promo._canvas_query(None) == {}
    assert promo._canvas_query("5244x2950") == {"w": "5244", "h": "2950"}


def test_check_locales():
    promo._check_locales(["en-US"], {"en-US": {}})
    with pytest.raises(typer.Exit):
        promo._check_locales(["en-US", "xx"], {"en-US": {}})


def test_repository_headlines_cover_capture_locales():
    headlines = promo.load_headlines(REPO / promo.HEADLINES)
    locales = tomllib.loads((REPO / "screenshots.toml").read_text())["locales"]
    promo._check_locales(locales, headlines)
    for locale in locales:
        assert headlines[locale]["video_end"]
        for slide in headlines[locale]["slides"]:
            assert set(slide) == {"line1", "line2", "accent", "sub"}


def test_cut_screens_writes_screens_and_detail_page(tmp_path):
    screens = {
        "list": Image.new("RGB", (1172, 2218), "white"),
        "detail": Image.new("RGB", (1172, 2218), "blue"),
    }
    promo._cut_screens(screens, tmp_path / "out")
    assert sorted(p.name for p in (tmp_path / "out").iterdir()) == [
        "preview_page.png",
        "screen_detail.png",
        "screen_list.png",
    ]
    left, top, right, bottom = promo.DETAIL_PAGE_BOX
    page = Image.open(tmp_path / "out" / "preview_page.png")
    assert page.size == (right - left, bottom - top)


def test_prepare_cuts_panorama(repo):
    width = 1360 * 3
    panorama = Image.new("RGBA", (width, 2868), (0, 0, 0, 255))
    # Mark each slide so the crops can be told apart.
    for index, color in enumerate([(255, 0, 0), (0, 255, 0), (0, 0, 255)]):
        panorama.paste(
            color + (255,), (index * 1360 + 94, 650, index * 1360 + 1266, 2868)
        )
    panorama.save(repo / "panorama.png")

    promo.prepare(repo / "panorama.png")

    assets = repo / promo.ASSETS_DIR
    left, top, right, bottom = promo.PANORAMA_SCREEN_BOX
    for name, color in [
        ("list", (255, 0, 0)),
        ("filter", (0, 255, 0)),
        ("detail", (0, 0, 255)),
    ]:
        screen = Image.open(assets / f"screen_{name}.png")
        assert screen.size == (right - left, bottom - top)
        assert screen.mode == "RGB"
        assert screen.getpixel((0, 0)) == color
        assert screen.getpixel((screen.width - 1, screen.height - 1)) == color
    assert (assets / "preview_page.png").is_file()


# ---------------------------------------------------------------------------
# Commands


def test_screenshots_frames_each_capture(repo, browser):
    capture(repo, "en-US", "iPhone_18_Pro_Max-02_filter.png", size=(100, 250))
    capture(repo, "en-US", "iPad_Pro_13_M5-01_docs.png")
    capture(repo, "en-US", "Unknown-01_docs.png")

    promo.screenshots(
        locales=["en-US"], config=repo / "screenshots.toml", output_dir=None, bare=False
    )

    target = repo / "store/screenshots/framed/en-US"
    assert sorted(p.name for p in target.iterdir()) == [
        "iPad_Pro_13_M5-01_docs-framed.png",
        "iPhone_18_Pro_Max-02_filter-framed.png",
    ]
    for path in target.iterdir():
        # App Store Connect rejects alpha.
        assert Image.open(path).mode == "RGB"

    page = browser.pages[0]
    queries = [query_of(url) for url in page.urls]
    iphone = next(q for q in queries if q["device"] == "iphone")
    assert iphone["slide"] == "2"
    assert iphone["ar"] == "2.50000"
    assert iphone["line1"] == "Two"
    assert iphone["img"].startswith("file://")
    assert "bare" not in iphone
    assert next(q for q in queries if q["device"] == "ipad")["line1"] == "One"
    assert page.viewports == [{"width": 300, "height": 600}] * 2


def test_screenshots_bare_keeps_transparency(repo, browser):
    capture(repo, "de-DE", "iPhone_18_Pro_Max-01_docs.png")

    promo.screenshots(
        locales=["de-DE"], config=repo / "screenshots.toml", output_dir=None, bare=True
    )

    path = repo / "store/device_screenshots/de-DE/iPhone_18_Pro_Max-01_docs-device.png"
    image = Image.open(path)
    assert image.mode == "RGBA"
    assert image.getpixel((0, 0))[3] == 0
    query = query_of(browser.pages[0].urls[0])
    assert query["bare"] == "1"
    assert query["screenW"] == "100"


def test_screenshots_rejects_locales_without_headlines(repo, browser):
    with pytest.raises(typer.Exit):
        promo.screenshots(
            locales=["fr-FR"],
            config=repo / "screenshots.toml",
            output_dir=repo / "out",
            bare=False,
        )
    assert browser.pages == []


def test_previews_builds_assets_and_query(repo, browser):
    for step in ("01_docs", "02_filter", "03_detail"):
        capture(repo, "en-US", f"iPhone_18_Pro_Max-{step}.png", size=(586, 1500))

    with mock.patch.object(promo, "_render_video") as render:
        promo.previews(
            locales=["en-US"],
            config=repo / "screenshots.toml",
            output_dir=repo / "previews",
            size="886x1920",
            fps=30,
        )

    assets = repo / promo.ASSETS_DIR / "en-US"
    screen = Image.open(assets / "screen_list.png")
    # Scaled to the scene's screen width, cropped to its height.
    assert screen.size == promo.PREVIEW_SCREEN_SIZE
    assert (assets / "preview_page.png").is_file()

    (_, scene, query, output, size, fps), _ = render.call_args
    assert scene == promo.SCENES_DIR / "paper_to_pixels.html"
    assert output == repo / "previews/en-US/paper_to_pixels.mp4"
    assert query["assets"] == assets.resolve().as_uri()
    assert query["s1_line1"] == "One"
    assert query["s3_accent"] == "c."
    assert "s4_line1" not in query
    assert query["end_sub"] == "The end"


def test_previews_requires_captures(repo, browser):
    capture(repo, "en-US", "iPhone_18_Pro_Max-01_docs.png")
    with (
        mock.patch.object(promo, "_render_video") as render,
        pytest.raises(typer.Exit),
    ):
        promo.previews(
            locales=["en-US"],
            config=repo / "screenshots.toml",
            output_dir=repo / "previews",
            size="886x1920",
            fps=30,
        )
    render.assert_not_called()


def test_still_writes_rgb_pngs(repo, browser):
    scene = repo / "store/promo/scenes/header.html"
    scene.touch()
    promo.still(scene, at=[0.5, 2.0], output_dir=repo / "out", canvas="200x100")
    assert sorted(p.name for p in (repo / "out").iterdir()) == [
        "header_200x100_00.50s.png",
        "header_200x100_02.00s.png",
    ]
    assert Image.open(repo / "out/header_200x100_00.50s.png").mode == "RGB"
    page = browser.pages[0]
    assert query_of(page.urls[0]) == {"w": "200", "h": "100"}
    assert page.seeks == [500.0, 2000.0]


def test_video_pipes_every_frame_to_ffmpeg(repo, browser):
    scene = repo / "store/promo/scenes/header.html"
    scene.touch()
    ffmpeg = mock.Mock()
    ffmpeg.wait.return_value = 0
    with mock.patch.object(promo.subprocess, "Popen", return_value=ffmpeg) as popen:
        promo.video(
            scene, output=repo / "out/v.mp4", size="600x900", fps=30, canvas=None
        )

    args = popen.call_args.args[0]
    assert args[0] == "ffmpeg"
    assert args[-1] == str(repo / "out/v.mp4")
    assert "crop=600:900,format=yuv420p" in args
    # 0.1 s at 30 fps.
    assert ffmpeg.stdin.write.call_count == 3
    ffmpeg.stdin.close.assert_called_once()
    # Rendered at the scale where the 300x600 canvas covers 600x900.
    assert browser.page_options[-1] == {
        "viewport": {"width": 300, "height": 600},
        "device_scale_factor": 2.0,
    }


def test_video_reports_ffmpeg_failure(repo, browser):
    scene = repo / "store/promo/scenes/header.html"
    scene.touch()
    ffmpeg = mock.Mock()
    ffmpeg.wait.return_value = 1
    with (
        mock.patch.object(promo.subprocess, "Popen", return_value=ffmpeg),
        pytest.raises(RuntimeError, match="ffmpeg failed"),
    ):
        promo.video(scene, output=repo / "v.mp4", size="600x900", fps=30, canvas=None)
