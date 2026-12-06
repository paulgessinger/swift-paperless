"""Every `swpngx` subcommand parses and prints its help."""

import pytest
import typer
from typer.testing import CliRunner

from swpngx.cli import app


def command_paths(group: typer.Typer, prefix: tuple[str, ...] = ()):
    for info in group.registered_commands:
        yield prefix + (info.name or info.callback.__name__.replace("_", "-"),)
    for info in group.registered_groups:
        path = prefix + (info.name,)
        yield path
        yield from command_paths(info.typer_instance, path)


COMMANDS = sorted(command_paths(app))


def test_every_subcommand_is_listed():
    names = {" ".join(path) for path in COMMANDS}
    assert {
        "frame",
        "frames download",
        "fonts download",
        "devices check",
        "devices migrate-prefix",
        "capture setup",
        "capture teardown",
        "capture capture",
        "promo prepare",
        "promo video",
        "promo still",
        "promo screenshots",
        "promo previews",
        "preview",
        "deliver",
    } <= names


@pytest.mark.parametrize("path", COMMANDS, ids=" ".join)
def test_help(path):
    result = CliRunner().invoke(app, [*path, "--help"])
    assert result.exit_code == 0, result.output
    assert "Usage:" in result.output


def test_no_args_shows_help():
    result = CliRunner().invoke(app, [])
    assert "Usage:" in result.output
