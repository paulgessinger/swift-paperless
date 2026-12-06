"""Offline contract tests: never call GitHub, ASC, Xcode, or the keychain."""

import argparse
import json
from pathlib import Path
import subprocess
import sys
from unittest.mock import patch

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import release_dispatch as dispatch

SHA = "a" * 40
CONFIG = "MARKETING_VERSION = 1.10.4\n"


@patch.object(dispatch.subprocess, "run")
@patch.object(dispatch, "contents", return_value=CONFIG)
@patch.object(dispatch, "resolve", return_value=SHA)
def test_maintenance_source_is_pinned_but_workflow_stays_on_main(
    resolve, contents, run, capsys
):
    args = dispatch.parser().parse_args(["--ref", "release/1.10", "--yes", "--dry-run"])
    dispatch.dispatch(args)
    command = run.call_args.args[0]
    assert command[command.index("--ref") + 1] == "main"
    inputs = json.loads(run.call_args.kwargs["input"])
    assert inputs["source_ref"] == SHA
    assert inputs["dry_run"] == "true"
    contents.assert_called_once_with(
        dispatch.REPOSITORY, SHA, "Config/Shared/Version.xcconfig"
    )
    output = capsys.readouterr().out
    assert "CI will calculate the build changelog" in output
    assert "Accumulated source changelog" not in output


@patch.object(dispatch.subprocess, "run")
@patch.object(dispatch, "contents", return_value=CONFIG)
@patch.object(dispatch, "resolve", return_value=SHA)
def test_default_release_uploads_main_with_ci_assigned_number(resolve, contents, run):
    dispatch.dispatch(dispatch.parser().parse_args(["--yes"]))
    resolve.assert_called_once_with(dispatch.REPOSITORY, "main")
    assert run.call_args.args[0][3] == "beta.yml"
    assert json.loads(run.call_args.kwargs["input"]) == {
        "dry_run": "false",
        "source_ref": SHA,
        "build_number": "",
    }


@patch.object(dispatch.subprocess, "run")
@patch.object(dispatch, "contents", return_value=CONFIG)
@patch.object(dispatch, "resolve", return_value=SHA)
def test_explicit_build_number_and_tooling_ref(resolve, contents, run):
    args = dispatch.parser().parse_args(
        [
            "--ref",
            "develop/v1.10.3",
            "--build-number",
            "222",
            "--workflow-ref",
            "ci/shared-release-tooling",
            "--yes",
        ]
    )
    dispatch.dispatch(args)
    command = run.call_args.args[0]
    assert command[command.index("--ref") + 1] == "ci/shared-release-tooling"
    assert json.loads(run.call_args.kwargs["input"])["build_number"] == "222"


@patch.object(dispatch.subprocess, "run")
@patch.object(dispatch, "resolve", side_effect=ValueError("Missing remote ref"))
def test_missing_source_cannot_dispatch(resolve, run):
    with pytest.raises(ValueError, match="Missing remote ref"):
        dispatch.dispatch(dispatch.parser().parse_args(["--yes"]))
    run.assert_not_called()


@pytest.mark.parametrize("value", ["-1", "0", "1;echo hi", "1.2"])
def test_rejects_invalid_build_numbers(value):
    with pytest.raises(argparse.ArgumentTypeError):
        dispatch.build_number(value)


def test_archive_uses_selected_source_and_central_signing_files(tmp_path):
    import shutil

    tooling = Path(__file__).resolve().parents[2]
    root = tmp_path
    source = root / "old source"
    config = source / "Config/Shared/Version.xcconfig"
    config.parent.mkdir(parents=True)
    config.write_text(CONFIG + "CURRENT_PROJECT_VERSION = 222\n")
    tools = root / "bin"
    tools.mkdir()
    # No asc/gh/security on PATH: this test cannot upload or sign anything.
    for command in ("dirname", "grep", "sed", "rm", "find", "head"):
        (tools / command).symlink_to(shutil.which(command))
    fake = (
        f"#!{sys.executable}\n"
        + """
import json, os, sys
from pathlib import Path
with open(os.environ["CALL_LOG"], "a") as log:
    log.write(json.dumps({"cwd": os.getcwd(), "args": sys.argv}) + "\\n")
if "-exportArchive" in sys.argv:
    export = Path(sys.argv[sys.argv.index("-exportPath") + 1])
    export.mkdir(parents=True)
    (export / "app.ipa").touch()
"""
    )
    for command in ("xcodegen", "xcodebuild"):
        path = tools / command
        path.write_text(fake)
        path.chmod(0o755)
    log = root / "calls.jsonl"
    subprocess.run(
        ["/bin/bash", str(tooling / "scripts/beta_ci.sh"), "--no-upload"],
        env={"PATH": str(tools), "SOURCE_ROOT": str(source), "CALL_LOG": str(log)},
        capture_output=True,
        text=True,
        check=True,
    )
    calls = [json.loads(line) for line in log.read_text().splitlines()]
    assert len(calls) == 3
    assert all((Path(call["cwd"]).resolve() == source.resolve() for call in calls))
    archive = calls[1]["args"]
    assert archive[archive.index("-xcconfig") + 1] == str(
        tooling / "scripts/CIArchiveSigning.xcconfig"
    )
    export = calls[2]["args"]
    assert export[export.index("-exportOptionsPlist") + 1] == str(
        tooling / "scripts/ExportOptions.plist"
    )
    assert config.read_text() == CONFIG + "CURRENT_PROJECT_VERSION = 222\n"


@patch.object(dispatch.subprocess, "check_output")
def test_github_helpers_quote_refs_and_decode_contents(check_output):
    import base64

    check_output.side_effect = [
        json.dumps({"sha": SHA}),
        json.dumps({"content": base64.b64encode(CONFIG.encode()).decode()}),
    ]
    assert dispatch.resolve("o/r", "release/1.10") == SHA
    assert dispatch.contents("o/r", SHA, "Config/Shared/Version.xcconfig") == CONFIG
    assert [call.args[0] for call in check_output.call_args_list] == [
        ("gh", "api", "repos/o/r/commits/release%2F1.10"),
        ("gh", "api", f"repos/o/r/contents/Config/Shared/Version.xcconfig?ref={SHA}"),
    ]


def test_marketing_version_ignores_comments_and_requires_the_setting():
    config = "// MARKETING_VERSION = 0.0.1\nMARKETING_VERSION = 1.10.4 \n"
    assert dispatch.marketing_version(config) == "1.10.4"
    with pytest.raises(ValueError, match="No MARKETING_VERSION"):
        dispatch.marketing_version("// MARKETING_VERSION = 1.0.0\n")


@patch.object(dispatch.subprocess, "run")
@patch.object(dispatch, "contents", return_value=CONFIG)
@patch.object(dispatch, "resolve", return_value=SHA)
def test_confirmation_required_without_yes(resolve, contents, run, monkeypatch):
    monkeypatch.setattr(dispatch.sys.stdin, "isatty", lambda: False, raising=False)
    with pytest.raises(ValueError, match="Not a terminal"):
        dispatch.dispatch(dispatch.parser().parse_args([]))
    run.assert_not_called()


@pytest.mark.parametrize(
    ("answer", "dispatched"), [("y", True), ("YES", True), ("", False), ("n", False)]
)
@patch.object(dispatch.subprocess, "run")
@patch.object(dispatch, "contents", return_value=CONFIG)
@patch.object(dispatch, "resolve", return_value=SHA)
def test_interactive_confirmation(
    resolve, contents, run, monkeypatch, answer, dispatched
):
    monkeypatch.setattr(
        dispatch.sys, "stdin", type("Tty", (), {"isatty": lambda self: True})()
    )
    monkeypatch.setattr("builtins.input", lambda prompt: answer)
    if dispatched:
        dispatch.dispatch(dispatch.parser().parse_args([]))
        run.assert_called_once()
    else:
        with pytest.raises(ValueError, match="Aborted"):
            dispatch.dispatch(dispatch.parser().parse_args([]))
        run.assert_not_called()


@patch.object(dispatch, "contents", return_value="no version here\n")
@patch.object(dispatch, "resolve", return_value=SHA)
def test_main_reports_errors_as_exit_message(resolve, contents, monkeypatch):
    monkeypatch.setattr(dispatch.sys, "argv", ["release_dispatch.py", "--yes"])
    with pytest.raises(SystemExit) as exit:
        dispatch.main()
    assert exit.value.code == "error: No MARKETING_VERSION in source Version.xcconfig"


@patch.object(
    dispatch.subprocess,
    "run",
    side_effect=subprocess.CalledProcessError(1, ["gh", "workflow", "run"]),
)
@patch.object(dispatch, "contents", return_value=CONFIG)
@patch.object(dispatch, "resolve", return_value=SHA)
def test_main_reports_failed_dispatch(resolve, contents, run, monkeypatch):
    monkeypatch.setattr(dispatch.sys, "argv", ["release_dispatch.py", "--yes"])
    with pytest.raises(SystemExit) as exit:
        dispatch.main()
    message = str(exit.value.code)
    assert message.startswith("error: ")
    assert "non-zero exit status 1" in message
