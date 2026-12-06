"""Offline tests for translate_metadata.py: the llm model is always a stub."""

import json
from pathlib import Path
from types import SimpleNamespace

import llm
import pytest
from typer.testing import CliRunner

import translate_metadata as tm


class StubModel:
    """Answers each prompt with the next reply, or a tagged echo of the text."""

    def __init__(self, replies: list[str] | None = None) -> None:
        self.replies = list(replies or [])
        self.prompts: list[str] = []

    def prompt(self, prompt: str) -> SimpleNamespace:
        self.prompts.append(prompt)
        if self.replies:
            reply = self.replies.pop(0)
        else:
            language = prompt.split(" to ", 1)[1].split(".", 1)[0]
            text = prompt.rsplit("Text to translate:\n", 1)[1]
            reply = f"[{language}] {text}"
        return SimpleNamespace(text=lambda: f"  {reply}\n")


def config(**overrides) -> tm.TranslationConfig:
    values = dict(
        target_languages={"de-DE": "German"},
        model_name="stub",
        dry_run=False,
        verbose=False,
        overwrite=False,
    )
    values.update(overrides)
    return tm.TranslationConfig(**values)


@pytest.fixture
def metadata(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    root = tmp_path / "metadata"
    default = root / "default"
    default.mkdir(parents=True)
    (default / "description.txt").write_text("A document app.\n")
    (default / "subtitle.txt").write_text("Paperless-ngx client\n")
    (default / "keywords.txt").write_text("documents,scan\n")
    (default / "name.txt").write_text("Swift Paperless\n")
    monkeypatch.setattr(tm, "METADATA_DIR", root)
    monkeypatch.setattr(tm, "SOURCE_DIR", default)
    return root


STOREKIT = {
    "identifier": "ABC",
    "products": [
        {
            "productID": "tip.small",
            "referenceName": "Small tip",
            "localizations": [
                {
                    "description": "A small tip",
                    "displayName": "Small",
                    "locale": "en_US",
                },
                {"description": "Kleines", "displayName": "Klein", "locale": "de"},
            ],
        },
        {
            "productID": "tip.large",
            "localizations": [
                {"description": "", "displayName": "Large", "locale": "en_US"}
            ],
        },
        {
            "productID": "tip.none",
            "localizations": [{"displayName": "x", "locale": "fr"}],
        },
        {
            "productID": "tip.empty",
            "localizations": [{"displayName": "", "locale": "en_US"}],
        },
    ],
}


@pytest.fixture
def storekit(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    path = tmp_path / "Testing.storekit"
    path.write_text(json.dumps(STOREKIT, indent=2))
    monkeypatch.setattr(tm, "STOREKIT_FILE", path)
    return path


@pytest.fixture
def model(monkeypatch: pytest.MonkeyPatch) -> StubModel:
    stub = StubModel()
    requested: list[str] = []

    def get_model(name: str) -> StubModel:
        requested.append(name)
        return stub

    monkeypatch.setattr(tm.llm, "get_model", get_model)
    stub.requested = requested
    return stub


# Prompts


def test_prompt_carries_language_text_and_file_context() -> None:
    prompt = tm.get_translation_prompt("Hello", "German", "description.txt")
    assert prompt.startswith("Translate the following text to German.")
    assert "App Store description" in prompt
    assert prompt.endswith("Text to translate:\nHello")
    assert "PREVIOUS ATTEMPT FAILED" not in prompt


def test_subtitle_prompt_states_the_length_limit_and_retry_reason() -> None:
    prompt = tm.get_translation_prompt("Hi", "French", "subtitle.txt", "too long")
    assert "30 characters or fewer" in prompt
    assert "PREVIOUS ATTEMPT FAILED: too long" in prompt


@pytest.mark.parametrize(
    "file_type, context",
    [("keywords.txt", "comma-separated"), ("release_notes.txt", "release notes")],
)
def test_prompt_context_per_file(file_type: str, context: str) -> None:
    assert context in tm.get_translation_prompt("x", "Polish", file_type)


def test_storekit_prompt() -> None:
    prompt = tm.get_storekit_prompt("Small", "Danish", "product display name")
    assert "to Danish" in prompt and "product display name" in prompt
    assert prompt.endswith("Text to translate:\nSmall")


# Languages


def test_parse_languages_accepts_codes_names_and_unknowns() -> None:
    assert tm.parse_languages(["de-DE", " french ", "", "Spanish", "pl"]) == {
        "de-DE": "German",
        "fr-FR": "French",
        "Spanish": "Spanish",
        "pl": "Polish",
    }


# Translating text and files


def test_translate_text_strips_the_reply() -> None:
    model = StubModel(["Hallo"])
    assert tm.translate_text(model, "Hello", "German", "description.txt") == (
        "Hallo",
        None,
    )
    assert len(model.prompts) == 1


def test_long_subtitle_is_retried_with_the_reason() -> None:
    model = StubModel(["x" * 31, "Kurz"])
    assert tm.translate_text(model, "Short", "German", "subtitle.txt") == ("Kurz", None)
    assert "Translation was 31 characters" in model.prompts[1]


def test_subtitle_still_too_long_after_retries_is_an_error() -> None:
    model = StubModel(["x" * 40] * tm.MAX_SUBTITLE_RETRIES)
    text, error = tm.translate_text(model, "Short", "German", "subtitle.txt")
    assert text == "x" * 40
    assert error == "exceeds 30 chars (40)"
    assert len(model.prompts) == tm.MAX_SUBTITLE_RETRIES


def test_other_files_are_not_length_checked() -> None:
    model = StubModel(["x" * 100])
    assert tm.translate_text(model, "a", "German", "description.txt")[1] is None


def test_translate_file_writes_the_translation(metadata: Path, tmp_path: Path) -> None:
    target = tmp_path / "de"
    target.mkdir()
    model = StubModel(["Eine App."])
    source = metadata / "default" / "description.txt"
    assert tm.translate_file(model, source, target, "German", config()) == (
        True,
        "translated",
    )
    assert (target / "description.txt").read_text() == "Eine App.\n"


def test_translate_file_skips(metadata: Path, tmp_path: Path) -> None:
    model = StubModel()
    source = metadata / "default" / "description.txt"
    (tmp_path / "description.txt").write_text("existing\n")
    assert tm.translate_file(model, source, tmp_path, "German", config()) == (
        False,
        "skipped (exists)",
    )

    empty = metadata / "default" / "empty.txt"
    empty.write_text("  \n")
    assert tm.translate_file(model, empty, tmp_path, "German", config()) == (
        False,
        "skipped (empty)",
    )

    dry = config(dry_run=True, overwrite=True)
    assert tm.translate_file(model, source, tmp_path, "German", dry) == (
        True,
        "would translate",
    )
    assert (tmp_path / "description.txt").read_text() == "existing\n"
    assert model.prompts == []


def test_translate_file_reports_failure_without_writing(metadata: Path, tmp_path):
    model = StubModel(["x" * 40] * tm.MAX_SUBTITLE_RETRIES)
    source = metadata / "default" / "subtitle.txt"
    ok, status = tm.translate_file(model, source, tmp_path, "German", config())
    assert not ok and "FAILED: exceeds 30 chars" in status
    assert not (tmp_path / "subtitle.txt").exists()


# StoreKit


def test_storekit_adds_missing_and_keeps_existing_locales(storekit: Path) -> None:
    model = StubModel()
    languages = {"de-DE": "German", "fr-FR": "French", "Klingon": "Klingon"}
    assert tm.translate_storekit(model, languages, config()) == 3

    data = json.loads(storekit.read_text())
    small, large = data["products"][0], data["products"][1]
    by_locale = {loc["locale"]: loc for loc in small["localizations"]}
    assert by_locale["de"] == {
        "description": "Kleines",
        "displayName": "Klein",
        "locale": "de",
    }
    assert by_locale["fr"] == {
        "description": "[French] A small tip",
        "displayName": "[French] Small",
        "locale": "fr",
    }
    # An empty English description is not sent to the model.
    assert large["localizations"][1:] == [
        {"description": "", "displayName": "[German] Large", "locale": "de"},
        {"description": "", "displayName": "[French] Large", "locale": "fr"},
    ]
    assert len(model.prompts) == 4
    assert storekit.read_text().endswith("}\n")


def test_storekit_overwrite_replaces_existing_locale(storekit: Path) -> None:
    model = StubModel()
    tm.translate_storekit(model, {"de-DE": "German"}, config(overwrite=True))
    small = json.loads(storekit.read_text())["products"][0]
    german = [loc for loc in small["localizations"] if loc["locale"] == "de"]
    assert german == [
        {
            "description": "[German] A small tip",
            "displayName": "[German] Small",
            "locale": "de",
        }
    ]


def test_storekit_dry_run_counts_without_writing(storekit: Path, capsys) -> None:
    before = storekit.read_text()
    count = tm.translate_storekit(None, {"fr-FR": "French"}, config(dry_run=True))
    assert count == 2
    assert storekit.read_text() == before
    out = capsys.readouterr().out
    assert "Small tip (fr): would translate" in out
    assert "tip.none: skipped (no English source)" in out
    assert "tip.empty: skipped (empty displayName)" in out


def test_storekit_missing_file_or_products(tmp_path: Path, monkeypatch) -> None:
    path = tmp_path / "Testing.storekit"
    monkeypatch.setattr(tm, "STOREKIT_FILE", path)
    assert tm.translate_storekit(StubModel(), {"de-DE": "German"}, config()) == 0
    path.write_text('{"products": []}')
    assert tm.translate_storekit(StubModel(), {"de-DE": "German"}, config()) == 0


# Model lookup


def test_unknown_model_lists_the_available_ones(monkeypatch, capsys) -> None:
    def unknown(name: str):
        raise llm.UnknownModelError(name)

    monkeypatch.setattr(tm.llm, "get_model", unknown)
    monkeypatch.setattr(
        tm.llm, "get_models", lambda: [SimpleNamespace(model_id="other-model")]
    )
    with pytest.raises(tm.typer.Exit):
        tm.get_model("missing")
    out = capsys.readouterr().out
    assert "Model 'missing' not found" in out
    assert "other-model" in out


# Commands


def test_translate_command_writes_each_language(metadata: Path, model) -> None:
    (metadata / "fr-FR").mkdir()
    (metadata / "fr-FR" / "keywords.txt").write_text("existant\n")

    result = CliRunner().invoke(
        tm.app, ["translate", "-l", "de-DE", "-l", "French", "-m", "stub-model"]
    )

    assert result.exit_code == 0, result.output
    assert model.requested == ["stub-model"]
    german = metadata / "de-DE"
    assert (german / "description.txt").read_text() == "[German] A document app.\n"
    assert (german / "keywords.txt").read_text() == "[German] documents,scan\n"
    assert not (german / "name.txt").exists()
    assert (metadata / "fr-FR" / "keywords.txt").read_text() == "existant\n"
    assert "Translated 5 file(s)" in result.output


def test_translate_command_dry_run_loads_no_model(metadata: Path, model) -> None:
    result = CliRunner().invoke(tm.app, ["translate", "-n", "-l", "it"])
    assert result.exit_code == 0, result.output
    assert model.requested == []
    assert not (metadata / "it").exists()
    assert "description.txt: would translate" in result.output


def test_translate_command_reports_nothing_translated(metadata: Path, model) -> None:
    (metadata / "pl").mkdir()
    for name in tm.TRANSLATABLE_FILES:
        (metadata / "pl" / name).write_text("istniejący\n")
    result = CliRunner().invoke(tm.app, ["translate", "-l", "pl", "-v"])
    assert result.exit_code == 0, result.output
    assert "No files were translated" in result.output
    assert model.prompts == []


def test_translate_command_needs_the_source_directory(
    tmp_path: Path, monkeypatch, model
) -> None:
    monkeypatch.setattr(tm, "SOURCE_DIR", tmp_path / "missing")
    result = CliRunner().invoke(tm.app, ["translate"])
    assert result.exit_code == 1
    assert "Source directory not found" in result.output


def test_translate_command_rejects_blank_languages(metadata: Path, model) -> None:
    result = CliRunner().invoke(tm.app, ["translate", "-l", " "])
    assert result.exit_code == 1
    assert "No valid target languages" in result.output


def test_no_subcommand_runs_translate(metadata: Path, model) -> None:
    result = CliRunner().invoke(tm.app, [])
    assert result.exit_code == 0, result.output
    assert model.requested == [tm.DEFAULT_MODEL]
    for code in tm.DEFAULT_TARGET_LANGUAGES:
        assert (metadata / code / "subtitle.txt").exists()


def test_storekit_command(storekit: Path, model) -> None:
    result = CliRunner().invoke(tm.app, ["storekit", "-l", "da", "-v"])
    assert result.exit_code == 0, result.output
    assert "Translated 2 StoreKit product localization(s)" in result.output
    products = json.loads(storekit.read_text())["products"]
    assert {
        "description": "[Danish] A small tip",
        "displayName": "[Danish] Small",
        "locale": "da",
    } in products[0]["localizations"]


def test_storekit_command_dry_run_and_nothing_to_do(storekit: Path, model) -> None:
    result = CliRunner().invoke(tm.app, ["storekit", "-n", "-l", "de-DE"])
    assert result.exit_code == 0, result.output
    assert model.requested == []
    # de exists for the only product with an English source and a name.
    assert "Small tip (de): skipped (exists)" in result.output
    assert "would translate" in result.output  # tip.large has no de yet

    result = CliRunner().invoke(tm.app, ["storekit", "-l", "Klingon"])
    assert result.exit_code == 0, result.output
    assert "No products were translated" in result.output


def test_storekit_command_rejects_blank_languages(storekit: Path, model) -> None:
    result = CliRunner().invoke(tm.app, ["storekit", "-l", ""])
    assert result.exit_code == 1


def test_list_command_marks_existing_languages(metadata: Path) -> None:
    (metadata / "nl-NL").mkdir()
    result = CliRunner().invoke(tm.app, ["list"], env={"COLUMNS": "120"})
    assert result.exit_code == 0, result.output
    lines = result.output.splitlines()
    [dutch] = [line for line in lines if "nl-NL" in line]
    assert "Dutch" in dutch and "exists" in dutch
    [german] = [line for line in lines if "de-DE" in line]
    assert "exists" not in german
