"""Reading the screenshot titles String Catalog."""

import json
from pathlib import Path

import pydantic
import pytest

from swpngx import string_catalog


def test_as_dict_flattens_translations():
    data = {
        "sourceLanguage": "en",
        "strings": {
            "title": {
                "extractionState": "manual",
                "localizations": {
                    "en": {"stringUnit": {"state": "translated", "value": "Hi"}},
                    "de": {"stringUnit": {"state": "needs_review", "value": "Hallo"}},
                    # Plural variations and other shapes have no string unit.
                    "fr": {"stringUnit": None},
                },
            },
            "empty": {"extractionState": "stale", "localizations": {}},
        },
    }
    catalog = string_catalog.load(json.dumps(data))
    assert catalog.source_language == "en"
    assert catalog.as_dict() == {"title": {"en": "Hi", "de": "Hallo"}, "empty": {}}


def test_load_accepts_bytes():
    data = b'{"sourceLanguage": "de", "strings": {}}'
    assert string_catalog.load(data).as_dict() == {}


def test_load_rejects_missing_fields():
    with pytest.raises(pydantic.ValidationError):
        string_catalog.load('{"strings": {}}')


def test_repository_catalog_has_english_titles():
    path = (
        Path(__file__).resolve().parents[2] / "store/screenshots/Screenshots.xcstrings"
    )
    titles = string_catalog.load(path.read_text(encoding="utf-8")).as_dict()
    assert titles
    assert all("en" in values for values in titles.values())
