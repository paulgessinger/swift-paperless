"""`swpngx preview`: page generation and the byte-range file handler."""

import base64
import io
from pathlib import Path
from unittest import mock

import pytest
import typer

from swpngx import preview


@pytest.fixture
def store(tmp_path: Path) -> Path:
    metadata = tmp_path / "metadata"
    for locale, files in {
        "default": {"name.txt": "Swift Paperless\n", "description.txt": "English"},
        "de-DE": {"description.txt": "Deutsch", "subtitle.txt": "  "},
        "review_information": {"notes.txt": "x"},
        ".hidden": {},
    }.items():
        (metadata / locale).mkdir(parents=True)
        for name, text in files.items():
            (metadata / locale / name).write_text(text)
    (metadata / "copyright.txt").write_text("2026")

    framed = tmp_path / "framed"
    for name in [
        "en-US/iPhone_18_Pro_Max-01_documents-framed.png",
        "en-US/iPad_Pro_13_M5-02_filter_tags-framed.png",
        "it/iPhone_18_Pro_Max-01_documents-framed.png",
    ]:
        (framed / name).parent.mkdir(parents=True, exist_ok=True)
        (framed / name).write_bytes(b"\x89PNG")

    previews = tmp_path / "previews"
    (previews / "en-US").mkdir(parents=True)
    (previews / "en-US" / "paper_to_pixels.mp4").write_bytes(b"mp4")

    promo = tmp_path / "promo"
    promo.mkdir()
    for name in ["header_1920x1080.mp4", "search_886x1920.png", "header_02.00s.png"]:
        (promo / name).write_bytes(b"x")
    return tmp_path


def test_load_app_title(store, tmp_path):
    assert preview.load_app_title(store / "metadata") == "Swift Paperless"
    assert preview.load_app_title(tmp_path / "nowhere") == "App"


def test_load_metadata_with_fallback(store):
    metadata = store / "metadata"
    items = preview.load_metadata(metadata / "de-DE", metadata / "default")
    by_label = {item.label: item for item in items}
    assert by_label["Description"].content == "Deutsch"
    assert not by_label["Description"].is_fallback
    assert by_label["App Name"].content == "Swift Paperless"
    assert by_label["App Name"].is_fallback
    # Blank files are left out.
    assert "Subtitle" not in by_label
    assert [item.label for item in items] == ["App Name", "Description"]


def test_get_locales_sorts_english_first(store):
    locales = preview.get_locales(store / "metadata", store / "framed", "default")
    # default is dropped in favour of en-US.
    assert locales == ["en-US", "de-DE", "it"]
    only_default = preview.get_locales(store / "metadata", store / "missing", "default")
    assert only_default == ["default", "de-DE"]


def test_get_screenshots(store):
    shots = preview.get_screenshots(store / "framed", "en-US")
    assert [(s.device_name, s.screen_name) for s in shots] == [
        ("iPad Pro 13 M5", "filter tags"),
        ("iPhone 18 Pro Max", "documents"),
    ]
    assert shots[0].src == "screenshots/en-US/iPad_Pro_13_M5-02_filter_tags-framed.png"
    assert preview.get_screenshots(store / "framed", "fr-FR") == []


def test_get_screenshots_embedded(store):
    (shot,) = preview.get_screenshots(store / "framed", "it", embed_images=True)
    prefix = "data:image/png;base64,"
    assert shot.src.startswith(prefix)
    assert base64.b64decode(shot.src[len(prefix) :]) == b"\x89PNG"


def test_get_previews_and_promo_assets(store):
    assert preview.get_previews(store / "previews", "en-US") == [
        "previews/en-US/paper_to_pixels.mp4"
    ]
    assert preview.get_previews(store / "previews", "de-DE") == []
    assets = preview.get_promo_assets(store / "promo")
    # Time-coded stills are skipped.
    assert [(a.name, a.is_video) for a in assets] == [
        ("header_1920x1080.mp4", True),
        ("search_886x1920.png", False),
    ]


def test_get_display_name():
    assert preview.get_display_name("de-DE") == "German"
    assert preview.get_display_name("xx") == "xx"


def test_generate_html_copies_assets(store, tmp_path):
    out = tmp_path / "out"
    out.mkdir()
    (out / "screenshots").mkdir()
    (out / "screenshots" / "stale.png").touch()

    index = preview.generate_html(
        store / "metadata",
        store / "framed",
        out,
        previews_dir=store / "previews",
        promo_dir=store / "promo",
    )

    html = index.read_text()
    assert index == out / "index.html"
    assert "Swift Paperless" in html
    assert "Deutsch" in html
    assert "screenshots/en-US/iPhone_18_Pro_Max-01_documents-framed.png" in html
    assert "previews/en-US/paper_to_pixels.mp4" in html
    assert "promo/header_1920x1080.mp4" in html
    assert not (out / "screenshots" / "stale.png").exists()
    assert (out / "screenshots/it/iPhone_18_Pro_Max-01_documents-framed.png").is_file()
    assert (out / "previews/en-US/paper_to_pixels.mp4").is_file()
    assert sorted(p.name for p in (out / "promo").iterdir()) == [
        "header_1920x1080.mp4",
        "search_886x1920.png",
    ]


def test_generate_html_escapes_metadata(store, tmp_path):
    (store / "metadata/default/description.txt").write_text("<script>x</script>")
    index = preview.generate_html(store / "metadata", store / "framed", tmp_path)
    assert "<script>x</script>" not in index.read_text()


def test_generate_html_requires_locales(tmp_path):
    with pytest.raises(typer.Exit):
        preview.generate_html(tmp_path / "a", tmp_path / "b", tmp_path)


def test_main_no_serve(store, tmp_path):
    out = tmp_path / "site"
    with mock.patch.object(preview, "serve_directory") as serve:
        preview.main(
            metadata_dir=store / "metadata",
            screenshots_dir=store / "framed",
            previews_dir=store / "previews",
            promo_dir=store / "promo",
            output_dir=out,
            no_serve=True,
        )
    serve.assert_not_called()
    assert (out / "index.html").is_file()


def test_main_serves_until_interrupted(store, tmp_path):
    server = mock.Mock()
    thread = mock.Mock()
    thread.join.side_effect = KeyboardInterrupt
    with (
        mock.patch.object(preview, "serve_directory", return_value=server) as serve,
        mock.patch.object(preview.threading, "Thread", return_value=thread),
        mock.patch.object(preview.webbrowser, "open") as browser,
    ):
        preview.main(
            metadata_dir=store / "metadata",
            screenshots_dir=store / "framed",
            previews_dir=store / "previews",
            promo_dir=store / "promo",
            port=9999,
            open_browser=True,
            output_dir=None,
        )
    temp_dir, port = serve.call_args.args
    assert port == 9999
    browser.assert_called_once_with("http://localhost:9999")
    server.shutdown.assert_called_once()
    # The generated temp directory is removed afterwards.
    assert not temp_dir.exists()


def test_main_requires_inputs(tmp_path):
    with pytest.raises(typer.Exit):
        preview.main(
            metadata_dir=tmp_path / "a",
            screenshots_dir=tmp_path / "b",
            no_serve=True,
        )


# ---------------------------------------------------------------------------
# Byte-range handler, driven over an in-memory socket


class FakeSocket:
    def __init__(self, request: bytes):
        self.rfile = io.BytesIO(request)
        self.sent = bytearray()

    def makefile(self, mode, *args, **kwargs):
        return self.rfile

    def sendall(self, data):
        self.sent += data


def get(directory: Path, path: str, range_header: str | None = None):
    headers = f"Range: {range_header}\r\n" if range_header else ""
    sock = FakeSocket(f"GET {path} HTTP/1.1\r\nHost: x\r\n{headers}\r\n".encode())
    preview.QuietHTTPRequestHandler(
        sock, ("127.0.0.1", 0), mock.Mock(), directory=str(directory)
    )
    head, _, body = bytes(sock.sent).partition(b"\r\n\r\n")
    lines = head.decode().split("\r\n")
    status = int(lines[0].split()[1])
    header_map = dict(line.split(": ", 1) for line in lines[1:])
    return status, header_map, body


@pytest.fixture
def served(tmp_path: Path) -> Path:
    (tmp_path / "video.mp4").write_bytes(bytes(range(10)))
    return tmp_path


def test_full_response_advertises_ranges(served):
    status, headers, body = get(served, "/video.mp4")
    assert status == 200
    assert headers["Accept-Ranges"] == "bytes"
    assert body == bytes(range(10))


@pytest.mark.parametrize(
    ("header", "content_range", "body"),
    [
        ("bytes=2-4", "bytes 2-4/10", bytes([2, 3, 4])),
        ("bytes=7-", "bytes 7-9/10", bytes([7, 8, 9])),
        ("bytes=8-100", "bytes 8-9/10", bytes([8, 9])),
        ("bytes=-3", "bytes 7-9/10", bytes([7, 8, 9])),
        ("bytes=-30", "bytes 0-9/10", bytes(range(10))),
    ],
)
def test_partial_content(served, header, content_range, body):
    status, headers, received = get(served, "/video.mp4", header)
    assert status == 206
    assert headers["Content-Range"] == content_range
    assert headers["Content-Length"] == str(len(body))
    assert headers["Accept-Ranges"] == "bytes"
    assert received == body


@pytest.mark.parametrize("header", ["bytes=20-", "bytes=5-2"])
def test_unsatisfiable_range(served, header):
    status, headers, body = get(served, "/video.mp4", header)
    assert status == 416
    assert headers["Content-Range"] == "bytes */10"
    assert body == b""


@pytest.mark.parametrize("header", ["bytes=-", "bytes=1-2,4-5", "items=0-1"])
def test_unsupported_ranges_serve_whole_file(served, header):
    status, _, body = get(served, "/video.mp4", header)
    assert status == 200
    assert body == bytes(range(10))


def test_missing_file_with_range(served):
    status, _, _ = get(served, "/missing.mp4", "bytes=0-1")
    assert status == 404


def test_server_ignores_dropped_connections():
    # Built without __init__, so no socket is bound.
    server = object.__new__(preview.PreviewServer)
    with mock.patch.object(
        preview.socketserver.ThreadingTCPServer, "handle_error"
    ) as handle:
        try:
            raise BrokenPipeError
        except BrokenPipeError:
            server.handle_error(None, None)
        handle.assert_not_called()
        try:
            raise ValueError
        except ValueError:
            server.handle_error(None, None)
        handle.assert_called_once()
