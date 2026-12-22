"""Behavior tests for app/device_crashes.py. devicectl and osascript are faked."""

from __future__ import annotations

import fcntl
import hashlib
import json
import stat
import subprocess
import time
from datetime import UTC, datetime
from pathlib import Path

import pytest

from app import device_crashes as dc

FIXTURE = Path(__file__).parent / "fixtures" / "gradus_ios_crash.ips"
REPO_ROOT = Path(__file__).resolve().parents[1]
NOW = datetime(2026, 12, 21, 10, 0, 0, tzinfo=UTC)
PHONE = "00000000-1111-4000-8000-00000000AAAA"
PAD = "00000000-2222-4000-8000-00000000BBBB"
PHONE_NAME = "Synthetic Owner's Phone"


def make_report(
    incident: str = "00000000-AAAA-4000-8000-000000000001",
    timestamp: str = "2026-12-20 14:15:03.00 -0500",
    bundle: str = "com.zerodelta.gradus.ios",
    bug_type: str = "309",
) -> str:
    """The fixture with its identifying header fields replaced."""
    head, body = FIXTURE.read_text(encoding="utf-8").split("\n", 1)
    header = json.loads(head) | {
        "incident_id": incident,
        "timestamp": timestamp,
        "bundleID": bundle,
        "bug_type": bug_type,
    }
    return json.dumps(header) + "\n" + body


def at(minute: int) -> str:
    """A header timestamp on 2026-12-20, `minute` minutes after 12:00 UTC."""
    return f"2026-12-20 {12 + minute // 60:02d}:{minute % 60:02d}:00.00 +0000"


def device_entry(identifier: str, name: str, product: str, **overrides) -> dict:
    hardware = {
        "reality": "physical",
        "platform": "iOS",
        "productType": product,
        "serialNumber": "SYNTHETICSERIAL",
    }
    entry = {
        "identifier": identifier,
        "hardwareProperties": hardware | overrides.pop("hardware", {}),
        "deviceProperties": {"name": name, "osVersionNumber": "26.1"},
        "connectionProperties": {"tunnelState": "disconnected"},
    }
    return entry | overrides


UNREACHABLE = (
    "ERROR: This device is not currently reachable. "
    "(com.apple.dt.CoreDeviceError error 1011 (0x3F3))"
)


LOCKED = (
    "ERROR: The operation failed because the device was still locked. "
    "(com.apple.dt.CoreDeviceError error 10003 (0x2713))"
)


class FakeSystem:
    """Stands in for xcrun devicectl and osascript behind the injectable runner."""

    def __init__(self) -> None:
        self.devices = [device_entry(PHONE, PHONE_NAME, "iPhone17,1")]
        self.files: dict[str, dict[str, str]] = {PHONE: {}}
        self.bug_types: dict[str, str] = {}
        self.fail: dict[str, object] = {}
        self.notify_result: object = 0
        self.list_text: str | None = None
        self.calls: list[list[str]] = []
        self.workdirs: list[Path] = []

    def add(self, relative: str, text: str, device: str = PHONE) -> None:
        self.files.setdefault(device, {})[relative] = text

    def __call__(self, argv: list[str]) -> subprocess.CompletedProcess[str]:
        self.calls.append(argv)
        if argv[0] == "/usr/bin/osascript":
            if isinstance(self.notify_result, Exception):
                raise self.notify_result
            return subprocess.CompletedProcess(argv, self.notify_result, "", "")
        args = argv[2:]
        if "--json-output" in args:
            out = Path(args[args.index("--json-output") + 1])
            self.workdirs.append(out.parent)
        device = args[args.index("--device") + 1] if "--device" in args else None
        key = device if device and args[0] == "device" else "list"
        if key in self.fail:
            failure = self.fail[key]
            if isinstance(failure, Exception):
                raise failure
            return subprocess.CompletedProcess(argv, 1, "", str(failure))
        if args[:2] == ["list", "devices"]:
            out.write_text(self.list_text or json.dumps({"result": {"devices": self.devices}}))
        elif args[:3] == ["device", "info", "files"]:
            listing = [
                {
                    "relativePath": rel,
                    "metadata": {
                        "extendedAttributes": {"bug_type": self.bug_types.get(rel, "309")}
                    },
                }
                for rel in self.files[device]
            ]
            out.write_text(json.dumps({"result": {"files": listing}}))
        elif args[:3] == ["device", "copy", "from"]:
            source = args[args.index("--source") + 1]
            if source in self.fail:
                return subprocess.CompletedProcess(argv, 1, "", str(self.fail[source]))
            Path(args[args.index("--destination") + 1]).write_text(self.files[device][source])
        return subprocess.CompletedProcess(argv, 0, "", "")

    def notifications(self) -> list[list[str]]:
        return [c for c in self.calls if c[0] == "/usr/bin/osascript"]


@pytest.fixture
def system() -> FakeSystem:
    return FakeSystem()


@pytest.fixture
def paths(tmp_path: Path) -> dc.Paths:
    return dc.Paths(tmp_path / "logs" / "device-crashes.log", tmp_path / "state")


def run(system: FakeSystem, paths: dc.Paths, *args: str) -> int:
    return dc.main(list(args) or ["collect"], runner=system, paths=paths, now=lambda: NOW)


def log_records(paths: dc.Paths) -> list[dict]:
    if not paths.log.exists():
        return []
    return [json.loads(line) for line in paths.log.read_text().splitlines()]


def test_collect_logs_a_crash_and_notifies_once(system, paths, capsys):
    system.add("Gradus-2026-12-20-141503.ips", make_report())
    assert run(system, paths) == 0
    [record] = log_records(paths)
    assert record == {
        "incident_id": "00000000-AAAA-4000-8000-000000000001",
        "crashed_at": "2026-12-20T19:15:03Z",
        "collected_at": "2026-12-21T10:00:00Z",
        "bundle_id": "com.zerodelta.gradus.ios",
        "version": "1.8.3",
        "build": "24",
        "device": "iPhone17,1",
        "os": "iPhone OS 26.1 (23B85)",
        "exception": "EXC_BREAKPOINT (SIGTRAP)",
        "termination": "SIGNAL Trace/BPT trap: 5",
        "frames": [
            "Gradus closure #1 in SnapshotStore.refresh()",
            "libsystem_kernel.dylib SnapshotStore.refresh()",
            "Gradus static GradusApp.$main()",
            "libsystem_kernel.dylib 0x1003",
            "Gradus main",
            "libsystem_kernel.dylib start",
            "Gradus frame_six",
            "libsystem_kernel.dylib frame_seven",
        ],
    }
    assert stat.S_IMODE(paths.log.stat().st_mode) == 0o600
    [call] = system.notifications()
    assert call[-2:] == ["Gradus crashed 1 time on iPhone", "Gradus"]
    assert capsys.readouterr().err == ""


def test_widget_crashes_are_collected(system, paths):
    system.add("Gradus-1.ips", make_report(bundle="com.zerodelta.gradus.ios.widget"))
    run(system, paths)
    assert log_records(paths)[0]["bundle_id"] == "com.zerodelta.gradus.ios.widget"


def test_only_gradus_ips_files_are_copied(system, paths):
    system.add("Gradus-1.ips", make_report("A"))
    system.add("Other-1.ips", make_report("B"))
    system.add("Gradus-2.txt", make_report("C"))
    system.add("Gradus-3.ips.synced", make_report("D"))
    run(system, paths)
    copied = [c[c.index("--source") + 1] for c in system.calls if "--source" in c]
    assert copied == ["Gradus-1.ips", "Gradus-3.ips.synced"]


def test_same_incident_in_root_and_retired_is_logged_once(system, paths):
    system.add("Gradus-1.ips", make_report("SAME"))
    system.add("Retired/Gradus-1.ips", make_report("SAME"))
    system.add("Retired/Gradus-renamed.ips", make_report("SAME"))
    run(system, paths)
    assert [r["incident_id"] for r in log_records(paths)] == ["SAME"]
    assert system.notifications()[0][-2] == "Gradus crashed 1 time on iPhone"


def test_dedupe_across_runs_uses_the_log(system, paths):
    system.add("Gradus-1.ips", make_report("ONE"))
    run(system, paths)
    system.add("Gradus-2.ips", make_report("TWO", at(5)))
    run(system, paths)
    assert [r["incident_id"] for r in log_records(paths)] == ["ONE", "TWO"]
    assert [c[-2] for c in system.notifications()] == [
        "Gradus crashed 1 time on iPhone",
        "Gradus crashed 1 time on iPhone",
    ]
    run(system, paths)
    assert len(log_records(paths)) == 2
    assert len(system.notifications()) == 2


def test_other_apps_and_other_bug_types_are_ignored(system, paths):
    system.add("Gradus-1.ips", make_report("X", bundle="com.example.other"))
    system.add("Gradus-2.ips", make_report("Y", bug_type="228"))
    system.bug_types["Gradus-3.ips"] = "228"
    system.add("Gradus-3.ips", make_report("Z"))
    assert run(system, paths) == 0
    assert log_records(paths) == []
    assert system.notifications() == []


def test_three_crashes_within_an_hour_is_a_crash_loop(system, paths):
    for index, minute in enumerate((0, 20, 59)):
        system.add(f"Gradus-{index}.ips", make_report(f"L{index}", at(minute)))
    run(system, paths)
    assert system.notifications()[0][-2] == "Gradus crashed 3 times on iPhone (crash loop)"


def test_slow_crashes_are_not_a_crash_loop(system, paths):
    for index, minute in enumerate((0, 61, 122)):
        system.add(f"Gradus-{index}.ips", make_report(f"S{index}", at(minute)))
    run(system, paths)
    assert system.notifications()[0][-2] == "Gradus crashed 3 times on iPhone"


def test_a_loop_is_recognised_across_runs(system, paths):
    system.add("Gradus-0.ips", make_report("R0", at(0)))
    system.add("Gradus-1.ips", make_report("R1", at(10)))
    run(system, paths)
    system.add("Gradus-2.ips", make_report("R2", at(20)))
    run(system, paths)
    assert system.notifications()[-1][-2] == "Gradus crashed 1 time on iPhone (crash loop)"


def test_ipad_wording(system, paths):
    system.devices = [device_entry(PAD, "Synthetic Pad", "iPad16,3")]
    system.add("Gradus-1.ips", make_report("P1"), PAD)
    system.add("Gradus-2.ips", make_report("P2", at(1)), PAD)
    run(system, paths)
    assert system.notifications()[0][-2] == "Gradus crashed 2 times on iPad"


def test_one_notification_per_run_for_two_devices(system, paths):
    system.devices.append(device_entry(PAD, "Synthetic Pad", "iPad16,3"))
    system.add("Gradus-1.ips", make_report("D1"))
    system.add("Gradus-2.ips", make_report("D2", at(1)), PAD)
    run(system, paths)
    [call] = system.notifications()
    assert call[-2] == "Gradus crashed 1 time on iPhone, 1 time on iPad"


def test_notification_passes_strings_through_argv_not_the_script(system, paths):
    system.add("Gradus-1.ips", make_report())
    run(system, paths)
    [call] = system.notifications()
    scripts = [call[i + 1] for i, part in enumerate(call) if part == "-e"]
    assert scripts[0] == "on run argv"
    assert not any("Gradus crashed" in line for line in scripts)
    assert call[-2] == "Gradus crashed 1 time on iPhone"


@pytest.mark.parametrize("result", [1, OSError("no osascript"), subprocess.TimeoutExpired("x", 60)])
def test_notification_failure_keeps_the_log_and_exit_zero(system, paths, capsys, result):
    system.notify_result = result
    system.add("Gradus-1.ips", make_report())
    assert run(system, paths) == 0
    assert len(log_records(paths)) == 1
    assert "notification" in capsys.readouterr().err


@pytest.mark.parametrize("failure", [UNREACHABLE, LOCKED, subprocess.TimeoutExpired("x", 60)])
def test_unreachable_device_is_one_stderr_line_and_exit_zero(system, paths, capsys, failure):
    system.fail[PHONE] = failure
    system.add("Gradus-1.ips", make_report())
    assert run(system, paths) == 0
    captured = capsys.readouterr()
    assert len(captured.err.splitlines()) == 1
    assert "unreachable" in captured.err
    assert PHONE not in captured.err and PHONE_NAME not in captured.err
    assert log_records(paths) == []


def test_unreachable_device_does_not_stop_the_others(system, paths):
    system.devices.append(device_entry(PAD, "Synthetic Pad", "iPad16,3"))
    system.fail[PHONE] = UNREACHABLE
    system.add("Gradus-1.ips", make_report("OK"), PAD)
    assert run(system, paths) == 0
    assert [r["incident_id"] for r in log_records(paths)] == ["OK"]


def test_a_device_that_drops_off_midway_still_notifies_for_logged_crashes(system, paths):
    system.add("Gradus-1.ips", make_report("ONE"))
    system.add("Gradus-2.ips", make_report("TWO"))
    system.fail["Gradus-2.ips"] = UNREACHABLE
    assert run(system, paths) == 0
    assert [r["incident_id"] for r in log_records(paths)] == ["ONE"]
    assert system.notifications()[0][-2] == "Gradus crashed 1 time on iPhone"


def test_a_failed_query_reports_only_the_error_codes(system, paths, capsys):
    system.fail[PHONE] = (
        f"ERROR: Failed for {PHONE_NAME}. (com.apple.dt.CoreDeviceError error 4 (0x04))\n"
        "  Connection failed. (com.apple.Mercury.error error 1000 (0x3E8))"
    )
    assert run(system, paths) == 1
    err = capsys.readouterr().err
    assert "com.apple.dt.CoreDeviceError 4, com.apple.Mercury.error 1000" in err
    assert PHONE_NAME not in err


def test_a_paired_device_without_a_reality_does_not_break_the_run(system, paths):
    old = device_entry("OLD", "Old Phone", "iPhone14,6")
    del old["hardwareProperties"]["reality"]
    system.devices.insert(0, old)
    system.add("Gradus-1.ips", make_report())
    assert run(system, paths) == 0
    assert len(log_records(paths)) == 1


def test_disconnected_tunnel_is_still_tried_and_non_iphones_are_skipped(system, paths):
    system.devices += [
        device_entry("SIM", "Simulator", "iPhone17,1", hardware={"reality": "simulated"}),
        device_entry("WATCH", "Watch", "Watch7,1", hardware={"platform": "watchOS"}),
    ]
    system.add("Gradus-1.ips", make_report())
    run(system, paths)
    queried = {c[c.index("--device") + 1] for c in system.calls if "--device" in c}
    assert queried == {PHONE}
    assert len(log_records(paths)) == 1


def test_device_option_limits_the_run(system, paths):
    system.devices.append(device_entry(PAD, "Synthetic Pad", "iPad16,3"))
    system.add("Gradus-1.ips", make_report("A"))
    system.add("Gradus-2.ips", make_report("B"), PAD)
    run(system, paths, "collect", "--device", PAD)
    assert [r["incident_id"] for r in log_records(paths)] == ["B"]


def test_a_malformed_report_is_reported_and_the_rest_still_logged(system, paths, capsys):
    system.add("Gradus-1.ips", "this is not json\n{}")
    system.add("Gradus-2.ips", make_report().split("\n")[0] + "\n{broken")
    system.add("Gradus-3.ips", make_report("GOOD"))
    assert run(system, paths) == 1
    assert [r["incident_id"] for r in log_records(paths)] == ["GOOD"]
    assert capsys.readouterr().err.count("cannot parse a crash report") == 2
    assert len(system.notifications()) == 1


def test_an_unparsable_device_list_exits_one(system, paths, capsys):
    system.list_text = "{not json"
    assert run(system, paths) == 1
    assert "device list" in capsys.readouterr().err


def test_log_has_no_device_name_identifier_serial_paths_or_reporter_key(system, paths):
    system.add("Gradus-1.ips", make_report())
    run(system, paths)
    text = paths.log.read_text()
    for private in (PHONE, PHONE_NAME, "SYNTHETICSERIAL", "crashReporterKey"):
        assert private not in text
    assert "SYNTHETIC-CRASH-REPORTER-KEY" not in text
    assert "/private/var" not in text and "/Users/" not in text and "Bundle/Application" not in text


def test_the_temporary_directory_is_always_removed(system, paths):
    system.add("Gradus-1.ips", make_report())
    run(system, paths)
    system.fail[PHONE] = UNREACHABLE
    run(system, paths)
    assert system.workdirs and not any(path.exists() for path in system.workdirs)


def test_run_command_kills_a_process_that_outlives_the_timeout():
    started = time.monotonic()
    with pytest.raises(subprocess.TimeoutExpired):
        dc.run_command(["sleep", "30"], timeout=0.3)
    assert time.monotonic() - started < 10
    assert dc.run_command.__defaults__ == (60,)


def test_an_overlapping_run_exits_zero_with_one_line(system, paths, capsys):
    paths.state_dir.mkdir(parents=True)
    with open(paths.state_dir / "device-crashes.lock", "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert run(system, paths) == 0
    assert len(capsys.readouterr().out.splitlines()) == 1
    assert system.calls == []
    assert run(system, paths) == 0
    assert system.calls


def test_since_install_before_and_after_mark_install(system, paths, capsys):
    system.add("Gradus-1.ips", make_report("OLD", at(0)))
    system.add("Gradus-2.ips", make_report("OLD2", at(5)))
    run(system, paths)
    capsys.readouterr()
    run(system, paths, "since-install", "--device", PHONE)
    assert capsys.readouterr().out == (
        "2 crashes since the last install (latest 2026-12-20T12:05:00Z, EXC_BREAKPOINT (SIGTRAP)).\n"
    )
    assert run(system, paths, "mark-install", "--device", PHONE) == 0
    run(system, paths, "since-install", "--device", PHONE)
    assert capsys.readouterr().out == "No crashes since the last install.\n"
    system.add("Gradus-3.ips", make_report("NEW", "2026-12-21 11:00:00.00 +0000"))
    run(system, paths)
    run(system, paths, "since-install", "--device", PHONE)
    assert capsys.readouterr().out.startswith("1 crash since the last install (latest 2026-12-21")


def test_since_install_ignores_crashes_from_other_device_types(system, paths, capsys):
    system.devices.append(device_entry(PAD, "Synthetic Pad", "iPad16,3"))
    system.add("Gradus-1.ips", make_report("PADCRASH"), PAD)
    run(system, paths)
    capsys.readouterr()
    run(system, paths, "since-install", "--device", PHONE)
    assert capsys.readouterr().out == "No crashes since the last install.\n"


def test_install_state_is_private_hashed_and_gitignored(system, paths):
    run(system, paths, "mark-install", "--device", PHONE)
    state = paths.state_dir / "device-installs.json"
    assert stat.S_IMODE(state.stat().st_mode) == 0o600
    data = json.loads(state.read_text())
    assert list(data) == [hashlib.sha256(PHONE.encode()).hexdigest()]
    assert data[hashlib.sha256(PHONE.encode()).hexdigest()] == "2026-12-21T10:00:00Z"
    assert PHONE not in state.read_text()
    assert [p.name for p in paths.state_dir.glob(".device-installs.*")] == []
    assert ".state/" in (REPO_ROOT / ".gitignore").read_text().splitlines()
