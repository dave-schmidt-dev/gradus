"""Hermetic tests for launchd/install-device-crashes.sh (no real launchctl)."""

from __future__ import annotations

import os
import plistlib
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
INSTALLER = REPO_ROOT / "launchd" / "install-device-crashes.sh"
LABEL = "local.gradus-device-crashes"

FAKE_LAUNCHCTL = """#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> "$FAKE_LOG"
case "$1" in
  print)
    if [[ "${FAKE_PRINT_FAILS:-0}" == 1 ]]; then echo "transport failure" >&2; exit 71; fi
    [[ -f "$FAKE_STATE" ]] || { echo "Could not find service" >&2; exit 113; }
    ;;
  bootstrap) touch "$FAKE_STATE" ;;
  bootout) rm -f "$FAKE_STATE" ;;
  *) exit 64 ;;
esac
"""


@pytest.fixture
def sandbox(tmp_path: Path) -> dict[str, Path]:
    python = tmp_path / "python3"
    python.write_text("#!/bin/sh\n", encoding="utf-8")
    python.chmod(0o755)
    launchctl = tmp_path / "launchctl"
    launchctl.write_text(FAKE_LAUNCHCTL, encoding="utf-8")
    launchctl.chmod(0o755)
    return {
        "home": tmp_path / "home",
        "python": python,
        "launchctl": launchctl,
        "log": tmp_path / "launchctl.log",
        "state": tmp_path / "loaded",
    }


def run_installer(sandbox: dict[str, Path], *args: str, **extra: str):
    environment = os.environ | {
        "GRADUS_HOME": str(sandbox["home"]),
        "GRADUS_PYTHON_PATH": str(sandbox["python"]),
        "GRADUS_LAUNCHCTL": str(sandbox["launchctl"]),
        "FAKE_LOG": str(sandbox["log"]),
        "FAKE_STATE": str(sandbox["state"]),
    }
    environment.update(extra)
    return subprocess.run(
        ["bash", str(INSTALLER), *args],
        cwd=REPO_ROOT,
        env=environment,
        text=True,
        capture_output=True,
        check=False,
    )


def plist_path(sandbox: dict[str, Path]) -> Path:
    return sandbox["home"] / "Library" / "LaunchAgents" / f"{LABEL}.plist"


def launchctl_calls(sandbox: dict[str, Path]) -> list[str]:
    return sandbox["log"].read_text(encoding="utf-8").splitlines()


def test_install_renders_a_600_second_agent_without_run_at_load(sandbox):
    result = run_installer(sandbox, "install")
    assert result.returncode == 0, result.stderr
    raw = plist_path(sandbox).read_bytes()
    assert b"__GRADUS_" not in raw
    plist = plistlib.loads(raw)
    assert plist["Label"] == LABEL
    assert plist["StartInterval"] == 600
    assert "RunAtLoad" not in plist
    assert plist["ProgramArguments"] == [
        str(sandbox["python"]),
        str(REPO_ROOT / "app" / "device_crashes.py"),
        "collect",
    ]
    assert plist["StandardErrorPath"].startswith(str(sandbox["home"]))
    assert (sandbox["home"] / "Library/Logs/homelab/gradus").is_dir()
    assert f"bootstrap gui/{os.getuid()} {plist_path(sandbox)}" in launchctl_calls(sandbox)
    assert "gradus launchd:" in result.stderr


def test_default_python_is_the_homebrew_interpreter():
    assert "/opt/homebrew/bin/python3" in INSTALLER.read_text(encoding="utf-8")


def test_install_is_idempotent(sandbox):
    assert run_installer(sandbox, "install").returncode == 0
    first = plist_path(sandbox).read_bytes()
    second = run_installer(sandbox, "install")
    assert second.returncode == 0, second.stderr
    assert plist_path(sandbox).read_bytes() == first
    assert "rendered" not in second.stderr
    calls = launchctl_calls(sandbox)
    assert sum(call.startswith("bootstrap") for call in calls) == 2
    assert calls.count(f"bootout gui/{os.getuid()}/{LABEL}") == 1
    assert sandbox["state"].exists()


def test_uninstall_removes_the_agent_and_its_plist(sandbox):
    run_installer(sandbox, "install")
    result = run_installer(sandbox, "uninstall")
    assert result.returncode == 0, result.stderr
    assert not plist_path(sandbox).exists()
    assert not sandbox["state"].exists()
    assert run_installer(sandbox, "uninstall").returncode == 0


def test_install_refuses_a_missing_python_before_touching_launchd(sandbox):
    result = run_installer(sandbox, "install", GRADUS_PYTHON_PATH=str(sandbox["home"] / "nope"))
    assert result.returncode == 66
    assert not plist_path(sandbox).exists()
    assert not sandbox["log"].exists()


def test_an_unreadable_launchctl_state_stops_the_install(sandbox):
    result = run_installer(sandbox, "install", FAKE_PRINT_FAILS="1")
    assert result.returncode == 70
    assert not any(call.startswith("bootstrap") for call in launchctl_calls(sandbox))


def test_unknown_commands_are_rejected(sandbox):
    result = run_installer(sandbox, "explode")
    assert result.returncode == 64
    assert "Usage:" in result.stderr
