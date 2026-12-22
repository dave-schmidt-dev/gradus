#!/usr/bin/env python3
"""Collect Gradus crash reports from paired iPhones and iPads.

Reads `.ips` reports through `devicectl`, appends one JSON line per new incident
to ~/Library/Logs/homelab/gradus/device-crashes.log (the log is also the dedupe
store), and raises one macOS notification per run. Only the product type is
recorded: no device name, identifier, serial or user path.

    collect [--device ID] | since-install --device ID | mark-install --device ID

Environment override: XCRUN.
"""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import hashlib
import itertools
import json
import os
import re
import subprocess
import sys
import tempfile
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path, PurePosixPath

TIMEOUT_SECONDS = 60
UNREACHABLE_CODES = {"1011": "not reachable", "10003": "locked"}
LOOP_WINDOW = timedelta(minutes=60)
BUNDLE_IDS = frozenset({"com.zerodelta.gradus.ios", "com.zerodelta.gradus.ios.widget"})
NOTIFY_SCRIPT = (
    "on run argv",
    "display notification (item 1 of argv) with title (item 2 of argv)",
    "end run",
)
_names = itertools.count()
Runner = Callable[[list[str]], "subprocess.CompletedProcess[str]"]


class CrashError(Exception):
    """A failure the run reports on stderr and survives."""


class Unreachable(CrashError): ...  # The device did not answer; not an error for the run.


class ParseError(CrashError): ...  # devicectl output or a crash report was unreadable.


@dataclass(frozen=True)
class Device:
    """A physical iPhone or iPad. The device name is deliberately never read."""

    identifier: str
    product_type: str


@dataclass(frozen=True)
class Paths:
    """The crash log and the state directory (install times, lock file)."""

    log: Path = Path.home() / "Library/Logs/homelab/gradus/device-crashes.log"
    state_dir: Path = Path(__file__).resolve().parents[1] / ".state"


def run_command(argv: list[str], timeout: float = TIMEOUT_SECONDS):
    """The one subprocess runner: a timeout kills the process and raises TimeoutExpired."""
    return subprocess.run(
        argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout, check=False
    )


@contextlib.contextmanager
def _try_lock(path: Path) -> Iterator[bool]:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
        else:
            yield True
    finally:
        os.close(fd)


def _xcrun(runner: Runner, *args: str) -> None:
    """Run `xcrun devicectl ARGS`; a timeout, an absent device or a locked one is Unreachable."""
    try:
        proc = runner([os.environ.get("XCRUN", "/usr/bin/xcrun"), "devicectl", *args])
    except subprocess.TimeoutExpired:
        raise Unreachable(f"timed out after {TIMEOUT_SECONDS}s") from None
    except OSError as error:
        raise CrashError(f"cannot run xcrun: {error.strerror}") from None
    if proc.returncode != 0:
        # Only the error domain and code: the full text names the device.
        codes = re.findall(r"\((\S+) error (-?\d+)", f"{proc.stdout}{proc.stderr}")
        for code, reason in UNREACHABLE_CODES.items():
            if ("com.apple.dt.CoreDeviceError", code) in codes:
                raise Unreachable(reason)
        detail = ", ".join(f"{domain} {code}" for domain, code in codes) or "no error code"
        raise CrashError(f"devicectl {args[0]} exited {proc.returncode} ({detail})")


def _devicectl_json(runner: Runner, workdir: Path, args: tuple[str, ...], parse: Callable):
    """Run a devicectl query with --json-output and apply parse to `result`."""
    out = workdir / f"out-{next(_names)}.json"
    _xcrun(runner, *args, "--json-output", str(out))
    try:
        return parse(json.loads(out.read_text(encoding="utf-8"))["result"])
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        raise ParseError(f"cannot parse the devicectl {args[0]} output") from None


def _devices(result: dict) -> list[Device]:
    # `tunnelState` is ignored on purpose: a "disconnected" device can answer.
    return [
        Device(d["identifier"], str(d["hardwareProperties"].get("productType") or "unknown"))
        for d in result["devices"]
        # A paired device not seen for a while has no `reality`.
        if d["hardwareProperties"].get("reality") == "physical"
        and d["hardwareProperties"].get("platform") in ("iOS", "iPadOS")
    ]


def _crash_files(result: dict) -> list[str]:
    """Relative paths of candidate Gradus reports, one per basename."""
    chosen: dict[str, str] = {}
    for entry in result["files"]:
        relative = entry["relativePath"]
        name = PurePosixPath(relative).name
        bug_type = entry.get("metadata", {}).get("extendedAttributes", {}).get("bug_type")
        if name.startswith("Gradus") and ".ips" in name and bug_type in (None, "309", 309):
            chosen.setdefault(name, relative)
    return list(chosen.values())


def _parse_time(value: object) -> datetime:
    text = str(value).strip()
    for parse in (
        datetime.fromisoformat,
        lambda t: datetime.strptime(t, "%Y-%m-%d %H:%M:%S.%f %z"),
    ):
        with contextlib.suppress(ValueError):
            parsed = parse(text)
            return (parsed if parsed.tzinfo else parsed.replace(tzinfo=UTC)).astimezone(UTC)
    raise ParseError(f"unreadable timestamp {text!r}")


def _stamp(moment: datetime) -> str:
    return moment.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _frames(body: dict) -> list[str]:
    """Up to 8 `image symbol` strings for the faulting thread."""
    images = body.get("usedImages") or []
    try:
        frames = body["threads"][body["faultingThread"]]["frames"]
    except (KeyError, IndexError, TypeError):
        return []
    lines = []
    for frame in frames[:8]:
        try:  # Basename only: the full image path embeds the install location.
            image = PurePosixPath(images[frame["imageIndex"]]["name"]).name
        except (KeyError, IndexError, TypeError):
            image = "?"
        lines.append(f"{image} {frame.get('symbol') or '0x%x' % (frame.get('imageOffset') or 0)}")
    return lines


def parse_report(text: str, device: Device, collected_at: datetime) -> dict | None:
    """Return the log record for a Gradus crash, None for any other report."""
    head, _, rest = text.partition("\n")
    try:
        header = json.loads(head)
        if str(header.get("bug_type")) != "309" or header.get("bundleID") not in BUNDLE_IDS:
            return None
        body = json.loads(rest)
        exception, termination = body.get("exception") or {}, body.get("termination") or {}
        signal_name = exception.get("signal")
        return {
            "incident_id": str(header["incident_id"]),
            "crashed_at": _stamp(_parse_time(header["timestamp"])),
            "collected_at": _stamp(collected_at),
            "bundle_id": header["bundleID"],
            "version": str(header.get("app_version", "")),
            "build": str(header.get("build_version", "")),
            "device": device.product_type,
            "os": str(header.get("os_version", "")),
            "exception": " ".join(
                str(p) for p in (exception.get("type"), signal_name and f"({signal_name})") if p
            ),
            "termination": " ".join(
                str(termination[k]) for k in ("namespace", "indicator") if termination.get(k)
            ),
            "frames": _frames(body),
        }
    except (ValueError, KeyError, TypeError, AttributeError):
        raise ParseError("cannot parse a crash report") from None


def read_log(path: Path) -> list[dict]:
    """Every parseable line of the crash log; the log is the dedupe store."""
    records = []
    with contextlib.suppress(OSError):
        for line in path.read_text(encoding="utf-8").splitlines():
            with contextlib.suppress(ValueError):
                if isinstance(entry := json.loads(line), dict) and "incident_id" in entry:
                    records.append(entry)
    return records


def append_log(path: Path, record: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a", encoding="utf-8", opener=lambda p, f: os.open(p, f, 0o600)) as handle:
        os.fchmod(handle.fileno(), 0o600)
        handle.write(json.dumps(record, separators=(",", ":")) + "\n")


def _family(product_type: object) -> str:
    return "iPad" if str(product_type).startswith("iPad") else "iPhone"


def _crash_time(record: dict) -> datetime | None:
    try:
        return _parse_time(record["crashed_at"])
    except (KeyError, ParseError):
        return None


def _is_loop(moments: list[tuple[datetime, bool]]) -> bool:
    """True when 3 crashes fall within 60 minutes and at least one is new."""
    moments = sorted(moments)
    for group in zip(moments, moments[1:], moments[2:], strict=False):
        if group[2][0] - group[0][0] <= LOOP_WINDOW and any(new for _, new in group):
            return True
    return False


def notification_text(new: list[dict], history: list[dict]) -> str:
    """`Gradus crashed N times on iPhone`, plus `(crash loop)` when it applies."""
    parts = []
    for family in ("iPhone", "iPad"):
        fresh = {r["incident_id"] for r in new if _family(r["device"]) == family}
        past = [r for r in history if _family(r.get("device")) == family and _crash_time(r)]
        loop = _is_loop([(_crash_time(r), r["incident_id"] in fresh) for r in past])
        if fresh:
            noun = "time" if len(fresh) == 1 else "times"
            parts.append(f"{len(fresh)} {noun} on {family}{' (crash loop)' if loop else ''}")
    return "Gradus crashed " + ", ".join(parts)


def notify(runner: Runner, message: str) -> None:
    """Best effort: a failed notification never loses the log or fails the run."""
    argv = ["/usr/bin/osascript", *(a for line in NOTIFY_SCRIPT for a in ("-e", line))]
    try:
        if runner([*argv, message, "Gradus"]).returncode == 0:
            return
    except (subprocess.TimeoutExpired, OSError):
        pass
    print("warning: could not raise the macOS notification", file=sys.stderr)


def _collect_device(
    runner: Runner,
    workdir: Path,
    device: Device,
    seen: set[str],
    new: list[dict],
    paths: Paths,
    now: datetime,
) -> bool:
    """Log one device's new crashes and add them to `new`; returns True on an error.

    `new` belongs to the caller so crashes logged before a device drops off still notify.
    """
    failed = False
    base = ("--device", device.identifier, "--domain-type", "systemCrashLogs")
    for relative in _devicectl_json(
        runner, workdir, ("device", "info", "files", *base), _crash_files
    ):
        target = workdir / f"report-{next(_names)}.ips"
        copy = ("device", "copy", "from", *base, "--source", relative, "--destination", str(target))
        try:
            _xcrun(runner, *copy)
            record = parse_report(target.read_text(encoding="utf-8", errors="replace"), device, now)
        except Unreachable:
            raise
        except (CrashError, OSError) as error:
            print(f"{_family(device.product_type)}: {error}", file=sys.stderr)
            failed = True
            continue
        if record is not None and record["incident_id"] not in seen:
            seen.add(record["incident_id"])
            append_log(paths.log, record)
            new.append(record)
    return failed


def collect(device_id: str | None, runner: Runner, paths: Paths, now: datetime) -> int:
    """Collect, log and notify. Exit 1 only for unparsable data or failed commands."""
    with _try_lock(paths.state_dir / "device-crashes.lock") as acquired:
        if not acquired:
            print("another collect run is in progress; skipping")
            return 0
        failed = False
        new: list[dict] = []
        seen = {str(r["incident_id"]) for r in read_log(paths.log)}
        with tempfile.TemporaryDirectory(prefix="gradus-crashes-") as tmp:
            try:
                devices = _devicectl_json(runner, Path(tmp), ("list", "devices"), _devices)
            except CrashError as error:
                print(f"device list failed: {error}", file=sys.stderr)
                return 1
            devices = [d for d in devices if device_id in (None, d.identifier)]
            if not devices and device_id is not None:
                print("the requested device is not in the device list", file=sys.stderr)
                return 1
            for device in devices:
                family = _family(device.product_type)
                try:
                    bad = _collect_device(runner, Path(tmp), device, seen, new, paths, now)
                except Unreachable as error:
                    print(f"{family} unreachable: {error}", file=sys.stderr)
                except CrashError as error:
                    print(f"{family}: {error}", file=sys.stderr)
                    failed = True
                else:
                    failed = failed or bad
        if new:
            notify(runner, notification_text(new, read_log(paths.log)))
        return 1 if failed else 0


def _install_times(paths: Paths) -> dict[str, str]:
    try:
        data = json.loads((paths.state_dir / "device-installs.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def mark_install(device_id: str, paths: Paths, now: datetime) -> int:
    """Record `now` as the install time, atomically and readable only by the owner."""
    installs = _install_times(paths) | {hashlib.sha256(device_id.encode()).hexdigest(): _stamp(now)}
    paths.state_dir.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=paths.state_dir, prefix=".device-installs.")  # mode 0600
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(installs, handle, indent=2, sort_keys=True)
    os.replace(name, paths.state_dir / "device-installs.json")
    return 0


def since_install(device_id: str, runner: Runner, paths: Paths) -> int:
    """Print the crashes logged for this device type since its recorded install."""
    marked = _install_times(paths).get(hashlib.sha256(device_id.encode()).hexdigest())
    since = _parse_time(marked) if marked else datetime.min.replace(tzinfo=UTC)
    product_type = None
    with tempfile.TemporaryDirectory(prefix="gradus-crashes-") as tmp:
        try:
            devices = _devicectl_json(runner, Path(tmp), ("list", "devices"), _devices)
            product_type = next(
                (d.product_type for d in devices if d.identifier == device_id), None
            )
        except CrashError as error:
            print(f"warning: device type unknown ({error}); counting every device", file=sys.stderr)
    crashes = [
        (moment, r)
        for r in read_log(paths.log)
        if (moment := _crash_time(r)) and moment > since and product_type in (None, r.get("device"))
    ]
    if not crashes:
        print("No crashes since the last install.")
        return 0
    moment, latest = max(crashes, key=lambda item: item[0])
    noun = "crash" if len(crashes) == 1 else "crashes"
    exception = latest.get("exception") or "unknown exception"
    print(f"{len(crashes)} {noun} since the last install (latest {_stamp(moment)}, {exception}).")
    return 0


def main(
    argv: list[str] | None = None,
    *,
    runner: Runner = run_command,
    paths: Paths | None = None,
    now: Callable[[], datetime] = lambda: datetime.now(UTC),
) -> int:
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("collect").add_argument("--device")
    for name in ("since-install", "mark-install"):
        commands.add_parser(name).add_argument("--device", required=True)
    args = parser.parse_args(argv)
    paths = paths or Paths()
    if args.command == "collect":
        return collect(args.device, runner, paths, now())
    if args.command == "mark-install":
        return mark_install(args.device, paths, now())
    return since_install(args.device, runner, paths)


if __name__ == "__main__":
    sys.exit(main())
