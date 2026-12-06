"""Pixel text wrapping used for screenshot titles."""

import pytest
from PIL import ImageFont
from pyphen import Pyphen

from swpngx.text_wrap import (
    TextWrapConfig,
    calculate_text_max_width,
    find_hyphenation_point,
    get_pyphen_dict,
    measure_text,
    normalize_whitespace,
    wrap_text_pixel,
)


@pytest.fixture(scope="module")
def font() -> ImageFont.FreeTypeFont:
    # Pillow's bundled FreeType font: same metrics on every machine.
    return ImageFont.load_default(size=20)


def test_measure_text(font):
    assert measure_text(font, "") == 0.0
    assert measure_text(font, "abc") == font.getlength("abc")
    assert measure_text(font, "abcabc") > measure_text(font, "abc")


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("  hello   world  ", "hello world"),
        ("line\nbreak\ttab", "line break tab"),
        ("\n\n", ""),
    ],
)
def test_normalize_whitespace(text, expected):
    assert normalize_whitespace(text) == expected


def test_calculate_text_max_width():
    assert calculate_text_max_width(1000, 60) == 880
    assert calculate_text_max_width(1000, 60, text_margin=0) == 940


def test_empty_text_has_no_lines(font):
    config = TextWrapConfig(max_width=100)
    assert wrap_text_pixel("", font, config) == []
    assert wrap_text_pixel(" \n ", font, config) == []


def test_short_text_stays_on_one_line(font):
    lines = wrap_text_pixel("Hello\n  world", font, TextWrapConfig(max_width=1000))
    assert [line.text for line in lines] == ["Hello world"]
    assert lines[0].width == font.getlength("Hello world")
    assert not lines[0].ends_with_hyphen


def test_wraps_at_word_boundaries(font):
    text = "one two three four five six seven"
    max_width = int(font.getlength("three four"))
    lines = wrap_text_pixel(text, font, TextWrapConfig(max_width=max_width))
    assert " ".join(line.text for line in lines) == text
    assert len(lines) > 1
    assert all(line.width <= max_width for line in lines)
    assert not any(line.ends_with_hyphen for line in lines)


def test_hyphenates_long_word_using_locale_dictionary(font):
    word = "Dokumentenverwaltung"
    max_width = int(font.getlength("Dokumenten-"))
    lines = wrap_text_pixel(word, font, TextWrapConfig(max_width=max_width), "de-DE")
    assert len(lines) >= 2
    assert lines[0].ends_with_hyphen
    assert lines[0].text.endswith("-")
    # The pieces rejoin to the original word, split at a dictionary position.
    assert "".join(line.text.rstrip("-") for line in lines) == word
    split = len(lines[0].text) - 1
    assert split in Pyphen(lang="de_DE").positions(word)


def test_hyphenation_respects_minimum_characters(font):
    config = TextWrapConfig(
        max_width=10_000, min_chars_before_hyphen=4, min_chars_after_hyphen=4
    )
    result = find_hyphenation_point(
        "documentation", font, 10_000, 0, Pyphen(lang="en_US"), config
    )
    assert result is not None
    first, rest = result
    assert len(first.rstrip("-")) >= 4 and len(rest) >= 4
    assert first.rstrip("-") + rest == "documentation"


def test_hyphenation_point_accounts_for_current_line(font):
    config = TextWrapConfig(max_width=100)
    pyphen = Pyphen(lang="en_US")
    # No room left on the line: no split fits.
    assert (
        find_hyphenation_point("documentation", font, 100, 100, pyphen, config) is None
    )
    assert find_hyphenation_point("documentation", font, 100, 0, None, config) is None


def test_disabled_hyphenation_force_breaks_overlong_word(font):
    word = "Dokumentenverwaltung"
    max_width = int(font.getlength("Dokumenten"))
    config = TextWrapConfig(max_width=max_width, hyphenate=False)
    lines = wrap_text_pixel(word, font, config, "de-DE")
    assert len(lines) >= 2
    assert all(line.width <= max_width for line in lines)
    assert all(line.ends_with_hyphen for line in lines[:-1])
    assert "".join(line.text.rstrip("-") for line in lines) == word


def test_cjk_locale_breaks_without_dictionary(font):
    config = TextWrapConfig(max_width=int(font.getlength("abcdef")))
    lines = wrap_text_pixel("abcdefghijklmnop", font, config, "ja")
    assert all(line.width <= config.max_width for line in lines)
    assert "".join(line.text.rstrip("-") for line in lines) == "abcdefghijklmnop"


def test_single_character_wider_than_limit_is_forced(font):
    lines = wrap_text_pixel("WW", font, TextWrapConfig(max_width=1, hyphenate=False))
    assert [line.text for line in lines] == ["W", "W"]


@pytest.mark.parametrize("locale", ["zh-Hans", "ja", "ko", "ar-SA", "he", "zh_Hant"])
def test_no_dictionary_for_unsupported_locales(locale):
    assert get_pyphen_dict(locale) is None


@pytest.mark.parametrize(
    ("locale", "pyphen_lang"),
    [
        ("de-DE", "de_DE"),
        ("de", "de_DE"),
        ("de_DE", "de_DE"),
        ("pl-PL", "pl_PL"),
        ("nb-NO", "nb_NO"),
        ("en-GB", "en_GB"),
        # Not in the table: the locale itself is tried.
        ("de-AT", "de_AT"),
        # Unknown language: English.
        ("xx-YY", "en_US"),
    ],
)
def test_dictionary_per_locale(locale, pyphen_lang):
    word = "Donaudampfschifffahrtsgesellschaft"
    found = get_pyphen_dict(locale)
    assert found is not None
    assert found.positions(word) == Pyphen(lang=pyphen_lang).positions(word)


@pytest.mark.xfail(
    strict=True,
    reason="The remainder after a hyphenation split is not wrapped again, "
    "so a long compound word leaves a line wider than max_width",
)
def test_lines_never_exceed_max_width_after_hyphenation(font):
    text = "Donaudampfschifffahrtsgesellschaftskapitän ist da"
    config = TextWrapConfig(max_width=150)
    lines = wrap_text_pixel(text, font, config, "de-DE")
    assert all(line.width <= config.max_width for line in lines)
