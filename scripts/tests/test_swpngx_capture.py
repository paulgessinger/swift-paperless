"""`swpngx capture`: config, command planning and backend setup.

simctl, xcodebuild, docker and the Paperless-ngx API are all faked; commands are
recorded instead of run.
"""

import asyncio
import subprocess
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import aiohttp
import pydantic
import pytest
import typer
from pypaperless.exceptions import TaskNotFoundError

from swpngx import capture

REPO = Path(__file__).resolve().parents[2]

CONFIG_TOML = """
locales = ["en-US", "de-DE"]
output_dir = "shots"
bundle_id = "com.example.app"
launch_wait = 1.0

[build]
scheme = "app"
project = "app.xcodeproj"
app_name = "App"
derived_data_path = "dd"

[preview]
url = "http://localhost:1234/api/"

[[simulators]]
device = "Phone"
udid = "UDID-PHONE"

[[simulators]]
device = "Duo_Outer"
udid = "UDID-DUO"
display = "primary"
pose = "Closed"

[[steps]]
name = "documents"
urls = ["x-paperless://documents"]

[[steps]]
name = "filter tags"
urls = ["x-paperless://a", "x-paperless://b"]
device_urls = { Duo_Outer = [] }
wait = 0.5
"""

DEVICES_TOML = """
[[device]]
id = "Phone"
simulator_name = "Phone 18"
asc_display_type = "IPHONE_67"

[[device]]
id = "Duo_Outer"
simulator_name = "iPhone Duo"
asc_display_type = "IPHONE_DUO"
"""


@pytest.fixture
def commands(monkeypatch) -> list[list[str]]:
    """Record run_command calls instead of spawning processes."""
    recorded: list[list[str]] = []

    def fake(args, *, check=True, dry_run=False, env=None):
        recorded.append(list(args))

    monkeypatch.setattr(capture, "run_command", fake)
    return recorded


@pytest.fixture
def config_file(tmp_path) -> Path:
    (tmp_path / "screenshots.toml").write_text(CONFIG_TOML)
    (tmp_path / "screenshot_devices.toml").write_text(DEVICES_TOML)
    return tmp_path / "screenshots.toml"


# ---------------------------------------------------------------------------
# Config


def test_load_capture_config(config_file):
    config = capture.load_capture_config(config_file)
    assert config.locales == ["en-US", "de-DE"]
    assert config.appearance == "light"
    assert config.status_bar_cellular_bars == 4
    assert config.build.configuration == "Release"
    assert config.preview.username == "admin"
    assert [s.device for s in config.simulators] == ["Phone", "Duo_Outer"]
    documents, tags = config.steps
    assert documents.wait == 3.0
    assert tags.urls_for("Phone") == ["x-paperless://a", "x-paperless://b"]
    assert tags.urls_for("Duo_Outer") == []


def test_repository_capture_config():
    config = capture.load_capture_config(REPO / "screenshots.toml")
    assert config.locales
    devices = capture.load_screenshot_devices(REPO / "screenshot_devices.toml")
    for simulator in config.simulators:
        capture.device_by_id(devices, simulator.device)


@pytest.mark.parametrize(
    "contents",
    [
        "not = [valid",
        CONFIG_TOML.replace('locales = ["en-US", "de-DE"]', "locales = []"),
        CONFIG_TOML.replace("launch_wait = 1.0", 'appearance = "sepia"'),
        CONFIG_TOML.replace("launch_wait = 1.0", "status_bar_cellular_bars = 5"),
        CONFIG_TOML.replace("launch_wait = 1.0", "unknown_key = 1"),
        CONFIG_TOML.replace('bundle_id = "com.example.app"', ""),
    ],
    ids=["toml", "no-locales", "appearance", "bars", "extra", "no-bundle-id"],
)
def test_load_capture_config_rejects_invalid_files(tmp_path, contents):
    path = tmp_path / "screenshots.toml"
    path.write_text(contents)
    with pytest.raises(typer.Exit):
        capture.load_capture_config(path)


def test_load_capture_config_requires_file(tmp_path):
    with pytest.raises(typer.Exit):
        capture.load_capture_config(tmp_path / "missing.toml")


@pytest.mark.xfail(
    strict=True,
    raises=pydantic.ValidationError,
    reason="CaptureConfig.build defaults to BuildConfig(), which has required "
    "fields, so a config without [build] fails to load",
)
def test_build_section_is_optional():
    capture.CaptureConfig.model_validate(
        {
            "output_dir": "shots",
            "bundle_id": "b",
            "simulators": [{"device": "d", "udid": "u"}],
        }
    )


@pytest.mark.xfail(
    strict=True,
    reason="validate_simulators does not run on the default, so a config "
    "without [[simulators]] loads with none",
)
def test_simulators_are_required():
    with pytest.raises(pydantic.ValidationError):
        capture.CaptureConfig.model_validate(
            {
                "output_dir": "shots",
                "bundle_id": "b",
                "build": {"scheme": "s", "project": "p", "app_name": "a"},
            }
        )


def test_step_config_rejects_unknown_keys():
    with pytest.raises(pydantic.ValidationError):
        capture.ScreenshotStepConfig(name="x", url="typo")


# ---------------------------------------------------------------------------
# Helpers


@pytest.mark.parametrize(
    ("value", "expected"),
    [("iPhone 18 Pro", "iPhone_18_Pro"), ("de-DE", "de-DE"), ("a/b:c", "a_b_c")],
)
def test_sanitize_filename(value, expected):
    assert capture.sanitize_filename(value) == expected


@pytest.mark.parametrize(
    ("url", "expected"),
    [
        ("http://host:1/", "http://host:1"),
        ("http://host:1/api/", "http://host:1"),
        ("http://host:1/api", "http://host:1"),
        ("http://host:1/paperless", "http://host:1/paperless"),
    ],
)
def test_normalize_preview_base_url(url, expected):
    assert capture.normalize_preview_base_url(url) == expected


def test_display_plan_runs():
    capture.display_plan(["en-US"], capture.default_step_configs())


def test_run_command_dry_run_spawns_nothing():
    with mock.patch.object(capture.subprocess, "Popen") as popen:
        capture.run_command(["echo", "hi"], dry_run=True)
    popen.assert_not_called()


def test_run_command_streams_output_and_checks_status():
    process = mock.Mock(stdout=["line one\n", "\n"])
    process.wait.return_value = 0
    with mock.patch.object(capture.subprocess, "Popen", return_value=process) as popen:
        capture.run_command(["tool", "arg"])
    assert popen.call_args.args[0] == ["tool", "arg"]

    process.wait.return_value = 3
    with mock.patch.object(capture.subprocess, "Popen", return_value=process):
        with pytest.raises(subprocess.CalledProcessError):
            capture.run_command(["tool"])
        capture.run_command(["tool"], check=False)


def test_simulator_commands(commands):
    capture.ensure_simulator_booted("UDID", dry_run=False)
    capture.configure_simulator(
        target="UDID",
        status_bar_time="09:41",
        status_bar_cellular_bars=2,
        appearance="dark",
        dry_run=False,
    )
    capture.install_app("UDID", Path("App.app"), dry_run=False)
    assert all(cmd[:2] == ["xcrun", "simctl"] for cmd in commands)
    assert [cmd[2] for cmd in commands] == [
        "boot",
        "bootstatus",
        "ui",
        "status_bar",
        "install",
    ]
    assert commands[2][3:] == ["UDID", "appearance", "dark"]
    status_bar = commands[3]
    assert status_bar[status_bar.index("--time") + 1] == "09:41"
    assert status_bar[status_bar.index("--cellularBars") + 1] == "2"


def build_config(tmp_path) -> capture.BuildConfig:
    return capture.BuildConfig(
        scheme="app",
        project=Path("app.xcodeproj"),
        app_name="App",
        derived_data_path=tmp_path / "dd",
    )


def test_build_app_dry_run(tmp_path):
    with mock.patch.object(capture.subprocess, "run") as run:
        path = capture.build_app_for_simulator(
            simulator_name="iPhone 18",
            simulator_udid="U",
            build=build_config(tmp_path),
            dry_run=True,
        )
    run.assert_not_called()
    assert path == tmp_path / "dd/iPhone_18/Build/Products/App.app"


def test_build_app_runs_xcodebuild(tmp_path):
    def fake_build(command, stdout, stderr):
        products = tmp_path / "dd/iPhone_18/Build/Products/Release-iphonesimulator"
        (products / "App.app").mkdir(parents=True)
        return subprocess.CompletedProcess(command, 0)

    with mock.patch.object(capture.subprocess, "run", side_effect=fake_build) as run:
        path = capture.build_app_for_simulator(
            simulator_name="iPhone 18",
            simulator_udid="U",
            build=build_config(tmp_path),
            dry_run=False,
        )
    command = run.call_args.args[0]
    assert command[0] == "xcodebuild"
    assert command[command.index("-destination") + 1] == "id=U"
    assert path.name == "App.app" and path.is_dir()
    assert (tmp_path / "dd/iPhone_18/build.log").is_file()


def test_build_app_failure_exits(tmp_path):
    failed = subprocess.CompletedProcess([], 65)
    with (
        mock.patch.object(capture.subprocess, "run", return_value=failed),
        pytest.raises(typer.Exit) as exit_info,
    ):
        capture.build_app_for_simulator(
            simulator_name="iPhone 18",
            simulator_udid="U",
            build=build_config(tmp_path),
            dry_run=False,
        )
    assert exit_info.value.exit_code == 65


def test_find_built_app(tmp_path):
    with pytest.raises(FileNotFoundError, match="Build products"):
        capture.find_built_app(tmp_path, "App")
    products = tmp_path / "Build/Products"
    old = products / "Debug-iphonesimulator/App.app"
    new = products / "Release-iphonesimulator/App.app"
    old.mkdir(parents=True)
    new.mkdir(parents=True)
    import os

    os.utime(old, (1, 1))
    assert capture.find_built_app(tmp_path, "App") == new
    with pytest.raises(FileNotFoundError, match="Other.app"):
        capture.find_built_app(tmp_path, "Other")


# ---------------------------------------------------------------------------
# Docker backend


@pytest.fixture
def compose_file(tmp_path, monkeypatch) -> Path:
    path = tmp_path / "compose.yml"
    monkeypatch.setattr(capture, "RENDERED_DOCKER_COMPOSE_FILE", path)
    return path


def test_render_docker_compose_file(compose_file):
    assert capture.render_docker_compose_file(" 2.15.3 ") == compose_file
    text = compose_file.read_text()
    assert "2.15.3" in text
    assert "{{" not in text
    with pytest.raises(typer.Exit):
        capture.render_docker_compose_file("  ")


def test_teardown(compose_file, commands):
    capture.teardown(volumes=True, pngx_tag="latest")
    capture.teardown(volumes=False, pngx_tag="latest")
    prefix = ["docker", "compose", "-p", "swpngx-screenshot", "-f", str(compose_file)]
    assert commands == [prefix + ["down", "-v"], prefix + ["down"]]


def test_manage_docker_backend(commands, tmp_path):
    with mock.patch.object(capture, "wait_for_docker_services") as wait:
        capture.manage_docker_backend(tmp_path / "c.yml", True, 5, "http://h")
    assert [cmd[-2:] for cmd in commands] == [["down", "-v"], ["up", "-d"]]
    wait.assert_called_once_with("http://h", 5)


class FakeResponse:
    def __init__(self, status=200, payload=None):
        self.status = status
        self.payload = payload

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        return False

    def raise_for_status(self):
        if self.status >= 400:
            raise aiohttp.ClientResponseError(
                request_info=mock.Mock(real_url="u"), history=(), status=self.status
            )

    async def json(self, content_type="application/json"):
        return self.payload


class FakeSession:
    """aiohttp.ClientSession stand-in replaying responses in order."""

    def __init__(self, responses):
        self.responses = responses
        self.requests: list[tuple[str, str, dict]] = []

    def __call__(self, *args, **kwargs):
        return self

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        return False

    def _next(self, method, url, kwargs):
        self.requests.append((method, url, kwargs))
        response = self.responses.pop(0)
        if isinstance(response, Exception):
            raise response
        return response

    def get(self, url, **kwargs):
        return self._next("GET", url, kwargs)

    def post(self, url, **kwargs):
        return self._next("POST", url, kwargs)


def test_authenticate(monkeypatch):
    session = FakeSession([FakeResponse(payload={"token": "tok"})])
    monkeypatch.setattr(capture.aiohttp, "ClientSession", session)
    token = asyncio.run(capture.authenticate("http://h/", "u", "p"))
    assert token == "tok"
    assert session.requests == [
        ("POST", "http://h/api/token/", {"json": {"username": "u", "password": "p"}})
    ]


def test_authenticate_failure(monkeypatch):
    monkeypatch.setattr(
        capture.aiohttp, "ClientSession", FakeSession([FakeResponse(status=401)])
    )
    with pytest.raises(capture.AuthenticationError):
        asyncio.run(capture.authenticate("http://h", "u", "p"))


def test_wait_for_backend_retries_until_ready(monkeypatch):
    session = FakeSession(
        [aiohttp.ClientConnectionError(), FakeResponse(status=503), FakeResponse()]
    )
    monkeypatch.setattr(capture.aiohttp, "ClientSession", session)
    monkeypatch.setattr(capture.asyncio, "sleep", mock.AsyncMock())
    asyncio.run(capture.wait_for_backend("http://h/", 60))
    assert [url for _, url, _ in session.requests] == ["http://h/api/"] * 3


def test_wait_for_backend_times_out(monkeypatch):
    monkeypatch.setattr(capture.aiohttp, "ClientSession", FakeSession([]))
    with pytest.raises(capture.BackendNotReadyError):
        asyncio.run(capture.wait_for_backend("http://h", 0))


def test_upload_documents_collects_task_ids(tmp_path, monkeypatch):
    for name in ("a.pdf", "b.pdf", "c.pdf", "d.pdf"):
        (tmp_path / name).write_bytes(b"%PDF")
    session = FakeSession(
        [
            FakeResponse(payload={"task_id": "t1"}),
            FakeResponse(payload="0123456789abcdef0123456789abcdef0123"),
            FakeResponse(payload=[{"task_id": "t3"}]),
        ]
    )
    monkeypatch.setattr(capture.aiohttp, "ClientSession", session)
    paperless = SimpleNamespace(_token="tok", base_url="http://h")
    task_ids = asyncio.run(capture.upload_documents(paperless, tmp_path))
    assert task_ids == ["t1", "0123456789abcdef0123456789abcdef0123", "t3"]
    method, url, kwargs = session.requests[0]
    assert url == "http://h/api/documents/post_document/"
    assert kwargs["headers"] == {"Authorization": "Token tok"}


# ---------------------------------------------------------------------------
# Paperless data


def test_random_payloads():
    tags = capture.generate_random_tags(3)
    assert len(tags) == 3
    assert tags[0]["name"].startswith("Load Test 0001 ")
    assert all(len(tag["color"]) == 7 for tag in tags)
    assert len({tag["name"] for tag in tags}) == 3
    assert capture.generate_random_correspondents(2)[1]["name"].startswith(
        "Load Test Correspondent 0002"
    )
    assert capture.generate_random_document_types(0) == []


def test_should_log_created_random_item():
    log = capture.should_log_created_random_item
    assert log(is_random_item=False, requested_count=1000, created_count=1)
    assert log(is_random_item=True, requested_count=20, created_count=7)
    assert not log(is_random_item=True, requested_count=500, created_count=7)
    assert log(is_random_item=True, requested_count=500, created_count=200)


def test_task_helpers():
    assert not capture.is_duplicate_task(None)
    assert capture.is_duplicate_task("It is a DUPLICATE of #3")
    assert capture.task_to_dict({"a": 1}) == {"a": 1}
    task = SimpleNamespace(
        task_id="t",
        status="s",
        result="r",
        related_document=1,
        id=2,
        task_file_name="f",
    )
    assert capture.task_to_dict(task)["task_file_name"] == "f"
    assert capture.normalize_task_status(None) is None
    assert capture.normalize_task_status("success") == "SUCCESS"
    assert capture.normalize_task_status(SimpleNamespace(value="failure")) == "FAILURE"
    assert capture.normalize_task_status(3) == "3"


@pytest.mark.parametrize(
    ("task", "document_id"),
    [
        ({"related_document": "12"}, 12),
        ({"related_document": "x", "result": "Success. New document id 7 created"}, 7),
        ({"result": "Not consuming a.pdf: duplicate of #44"}, 44),
        ({"result": "no id"}, None),
        ({}, None),
    ],
)
def test_extract_document_id(task, document_id):
    assert capture.extract_document_id(task) == document_id


class FakeItem(SimpleNamespace):
    pass


class FakeResource:
    def __init__(self, items=()):
        self.items = list(items)
        self.drafts: list[dict] = []

    def draft(self, **data):
        self.drafts.append(data)
        if data["name"] == "Broken":
            raise RuntimeError("exists")
        resource = self

        class Draft:
            async def save(self):
                resource.items.append(
                    FakeItem(name=data["name"], id=len(resource.items) + 1)
                )
                return len(resource.items)

        return Draft()

    def __aiter__(self):
        async def generate():
            for item in self.items:
                yield item

        return generate()


class FakePaperless:
    def __init__(self, tasks=None):
        self.tags = FakeResource()
        self.correspondents = FakeResource()
        self.document_types = FakeResource()
        self.storage_paths = FakeResource()
        self.task_results = tasks or {}
        self.updated: dict[int, SimpleNamespace] = {}

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        return False

    async def tasks(self, task_id):
        result = self.task_results[task_id]
        if isinstance(result, list):
            result = result.pop(0)
        if isinstance(result, Exception):
            raise result
        return result

    async def documents(self, document_id):
        paperless = self

        class Doc(SimpleNamespace):
            async def update(self):
                paperless.updated[document_id] = self

        return Doc()


def test_create_entities():
    paperless = FakePaperless()
    asyncio.run(capture.create_tags(paperless, random_tag_count=2))
    asyncio.run(capture.create_correspondents(paperless, 1))
    asyncio.run(capture.create_document_types(paperless, 1))
    asyncio.run(capture.create_storage_paths(paperless))
    assert len(paperless.tags.items) == len(capture.TAGS) + 2
    assert len(paperless.correspondents.items) == len(capture.CORRESPONDENTS) + 1
    assert len(paperless.document_types.items) == len(capture.DOCUMENT_TYPES) + 1
    assert [i.name for i in paperless.storage_paths.items] == ["Path A", "Path B"]


def test_create_tags_survives_failures(monkeypatch):
    monkeypatch.setattr(capture, "TAGS", [{"name": "Broken"}, {"name": "Fine"}])
    paperless = FakePaperless()
    asyncio.run(capture.create_tags(paperless))
    assert [i.name for i in paperless.tags.items] == ["Fine"]


def test_fetch_resource_map_skips_bad_items():
    resource = FakeResource(
        [FakeItem(name="A", id=1), FakeItem(name="B", id="x"), FakeItem(name="C")]
    )
    assert asyncio.run(capture.fetch_resource_map(resource)) == {"A": 1}


def test_wait_for_processing_resolves_tasks():
    done = {"status": "SUCCESS", "related_document": 1}
    paperless = FakePaperless(
        {
            "ok": [{"status": "PENDING"}, done],
            "dup": {"status": "FAILURE", "result": "duplicate of #2"},
            "bad": {"status": "REVOKED", "result": "stopped"},
            "gone": ValueError("boom"),
        }
    )
    with mock.patch.object(capture.asyncio, "sleep", mock.AsyncMock()):
        details = asyncio.run(
            capture.wait_for_processing(
                paperless, ["ok", "dup", "bad", "gone"], poll_interval=0
            )
        )
    assert details["ok"] == done
    assert details["dup"]["result"] == "duplicate of #2"
    # Missing from three polls in a row: assumed complete.
    assert "gone" not in details


def test_wait_for_processing_without_tasks():
    assert asyncio.run(capture.wait_for_processing(FakePaperless(), [])) == {}


def test_wait_for_processing_times_out():
    with pytest.raises(capture.DocumentUploadError):
        asyncio.run(capture.wait_for_processing(FakePaperless(), ["t"], timeout=0))


def test_fetch_tasks_by_id_drops_missing():
    paperless = FakePaperless(
        {"a": {"status": "SUCCESS"}, "b": TaskNotFoundError("b"), "c": RuntimeError()}
    )
    assert asyncio.run(capture.fetch_tasks_by_id(paperless, ["a", "b", "c"])) == {
        "a": {"status": "SUCCESS"}
    }


def test_assign_metadata_rotates_entities():
    paperless = FakePaperless()
    paperless.tags.items = [FakeItem(name="Inbox", id=1), FakeItem(name="Bank", id=2)]
    paperless.correspondents.items = [FakeItem(name="UBS", id=5)]
    asyncio.run(capture.assign_metadata(paperless, [10, 11]))
    assert paperless.updated[10].tags == [1, 2]
    assert paperless.updated[11].tags == [2, 1]
    assert paperless.updated[10].correspondent == 5
    assert not hasattr(paperless.updated[10], "document_type")


def test_assign_metadata_without_entities():
    paperless = FakePaperless()
    asyncio.run(capture.assign_metadata(paperless, [1]))
    asyncio.run(capture.assign_metadata(paperless, []))
    assert paperless.updated == {}


def test_setup_populates_backend(tmp_path, compose_file, commands, monkeypatch):
    (tmp_path / "a.pdf").write_bytes(b"%PDF")
    paperless = FakePaperless({"t1": {"status": "SUCCESS", "related_document": 3}})
    paperless.tags.items = []
    monkeypatch.setattr(capture, "wait_for_docker_services", mock.Mock())
    monkeypatch.setattr(capture, "authenticate", mock.AsyncMock(return_value="tok"))
    monkeypatch.setattr(capture, "Paperless", mock.Mock(return_value=paperless))
    monkeypatch.setattr(
        capture, "upload_documents", mock.AsyncMock(return_value=["t1"])
    )

    capture.setup(
        recreate=False,
        url="http://h",
        username="u",
        password="p",
        fixtures_dir=tmp_path,
        wait_timeout=5,
        pngx_tag="latest",
        random_tags=0,
        random_correspondents=0,
        random_document_types=0,
    )

    assert [cmd[-2:] for cmd in commands] == [["up", "-d"]]
    capture.Paperless.assert_called_once_with("http://h", "tok")
    assert paperless.updated[3].tags == [1, 2]


@pytest.mark.parametrize(
    "error", [capture.BackendNotReadyError("x"), capture.AuthenticationError("x")]
)
def test_setup_reports_backend_errors(tmp_path, compose_file, commands, error):
    with (
        mock.patch.object(capture, "wait_for_docker_services", side_effect=error),
        pytest.raises(typer.Exit),
    ):
        capture.setup(fixtures_dir=tmp_path, url="http://h")


def test_setup_requires_pdf_fixtures(tmp_path, compose_file, commands):
    with (
        mock.patch.object(capture, "wait_for_docker_services"),
        pytest.raises(typer.Exit),
    ):
        capture.setup(fixtures_dir=tmp_path, url="http://h")
    with (
        mock.patch.object(capture, "wait_for_docker_services"),
        pytest.raises(typer.Exit),
    ):
        capture.setup(fixtures_dir=tmp_path / "missing", url="http://h")


# ---------------------------------------------------------------------------
# capture command


@pytest.fixture
def token(monkeypatch):
    monkeypatch.setattr(capture, "authenticate", mock.AsyncMock(return_value="tok"))


def test_capture_dry_run_plans_every_screenshot(
    config_file, commands, token, monkeypatch
):
    monkeypatch.chdir(config_file.parent)
    with mock.patch.object(capture.subprocess, "run") as xcodebuild:
        capture.capture(
            config=config_file, skip_build=False, dry_run=True, devices=None
        )
    xcodebuild.assert_not_called()

    capture.authenticate.assert_awaited_once_with(
        "http://localhost:1234", "admin", "admin"
    )
    screenshots = [cmd for cmd in commands if cmd[2:3] == ["io"]]
    paths = sorted(Path(cmd[-1]).relative_to("shots").as_posix() for cmd in screenshots)
    assert paths == [
        "de-DE/Duo_Outer-01_documents.png",
        "de-DE/Duo_Outer-02_filter_tags.png",
        "de-DE/Phone-01_documents.png",
        "de-DE/Phone-02_filter_tags.png",
        "en-US/Duo_Outer-01_documents.png",
        "en-US/Duo_Outer-02_filter_tags.png",
        "en-US/Phone-01_documents.png",
        "en-US/Phone-02_filter_tags.png",
    ]
    duo_shot = next(cmd for cmd in screenshots if "Duo_Outer" in cmd[-1])
    assert duo_shot[duo_shot.index("--display") + 1] == "primary"
    assert "--display" not in next(cmd for cmd in screenshots if "Phone" in cmd[-1])

    launches = [cmd for cmd in commands if cmd[2:3] == ["launch"]]
    phone_tags = next(
        cmd for cmd in launches if "UDID-PHONE" in cmd and "x-paperless://a" in cmd
    )
    assert phone_tags[phone_tags.index("--preview-token") + 1] == "tok"
    assert phone_tags[phone_tags.index("--preview-url") + 1] == "http://localhost:1234"
    assert phone_tags.count("--open-url") == 2
    duo_launches = [cmd for cmd in launches if "UDID-DUO" in cmd]
    # device_urls empties the Duo's second step.
    assert sum("--open-url" in cmd for cmd in duo_launches) == 2
    assert any(cmd[2:3] == ["uninstall"] for cmd in commands)


def test_capture_filters_devices(config_file, commands, token, monkeypatch):
    monkeypatch.chdir(config_file.parent)
    capture.capture(
        config=config_file, skip_build=True, dry_run=True, devices=["Phone"]
    )
    targets = {cmd[3] for cmd in commands if cmd[2:3] == ["io"]}
    assert targets == {"UDID-PHONE"}


def test_capture_unknown_device_filter(config_file, commands, token):
    with pytest.raises(typer.Exit):
        capture.capture(
            config=config_file, skip_build=True, dry_run=True, devices=["X"]
        )


def test_capture_requires_known_devices(config_file, commands, token):
    (config_file.parent / "screenshot_devices.toml").write_text(
        DEVICES_TOML.split('[[device]]\nid = "Duo_Outer"')[0]
    )
    with pytest.raises(KeyError, match="Duo_Outer"):
        capture.capture(config=config_file, skip_build=True, dry_run=True, devices=None)


def test_capture_without_build_reports_failure(
    config_file, commands, token, monkeypatch
):
    # No dry run, no build: capture looks for an existing app and fails per device.
    monkeypatch.chdir(config_file.parent)
    with pytest.raises(typer.Exit):
        capture.capture(
            config=config_file, skip_build=True, dry_run=False, devices=["Phone"]
        )
