"""Contract tests for gateLegs input globs in .release/release-adapter.json."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).parents[1]
ADAPTER_PATH = ROOT / ".release" / "release-adapter.json"


def _tracked_files() -> set[str]:
    result = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z"],
        capture_output=True,
        check=True,
    )
    return {entry for entry in result.stdout.decode("utf-8").split("\0") if entry}


def _load_gate_legs() -> dict:
    adapter = json.loads(ADAPTER_PATH.read_text(encoding="utf-8"))
    return adapter["gateLegs"]


def _matched_tracked(patterns: list[str], tracked: set[str]) -> set[str]:
    matched: set[str] = set()
    for pattern in patterns:
        for path in ROOT.glob(pattern):
            if path.is_file():
                rel = path.relative_to(ROOT).as_posix()
                if rel in tracked:
                    matched.add(rel)
    return matched


def test_every_gate_leg_input_pattern_matches_a_tracked_file() -> None:
    """Every declared common or per-leg input glob must match at least one tracked file."""
    tracked = _tracked_files()
    gate_legs = _load_gate_legs()

    labeled_patterns: list[tuple[str, str]] = [
        ("commonInputs", pattern) for pattern in gate_legs["commonInputs"]
    ]
    for leg_name, leg_body in gate_legs["legs"].items():
        for pattern in leg_body["inputs"]:
            labeled_patterns.append((leg_name, pattern))

    assert labeled_patterns, "expected gateLegs input patterns"
    failures: list[str] = []
    for owner, pattern in labeled_patterns:
        matches = {
            path.relative_to(ROOT).as_posix() for path in ROOT.glob(pattern) if path.is_file()
        }
        if not matches:
            failures.append(f"{owner}: {pattern!r} matches no file in checkout")
        elif not (matches & tracked):
            failures.append(f"{owner}: {pattern!r} matches only untracked files")

    assert not failures, "\n".join(failures)


def test_no_leg_exceeds_the_release_tool_pattern_limit() -> None:
    """release_tools rejects the whole adapter when one leg lists over 64 patterns."""
    legs = _load_gate_legs()["legs"]
    over = {name: len(leg["inputs"]) for name, leg in legs.items() if len(leg["inputs"]) > 64}
    assert not over


def test_pytest_leg_covers_hook_config_fixtures_launchd_and_xcschemes() -> None:
    """The pytest leg must hash hook, lint, launchd, fixture, and scheme inputs it tests."""
    tracked = _tracked_files()
    gate_legs = _load_gate_legs()
    pytest_covered = _matched_tracked(gate_legs["legs"]["pytest"]["inputs"], tracked)

    required_literal = {
        ".pre-commit-config.yaml",
        ".swiftlint-baseline.json",
        "scripts/pre-push-full-gate.sh",
    }
    assert required_literal <= tracked
    assert required_literal <= pytest_covered

    launchd_python = {
        path for path in tracked if path.startswith("launchd/lib/") and path.endswith(".py")
    }
    assert launchd_python, "expected tracked Python helpers under launchd/lib/"
    assert launchd_python <= pytest_covered

    fixtures = {path for path in tracked if path.startswith("tests/fixtures/")}
    assert "tests/fixtures/gradus_ios_crash.ips" in fixtures
    assert "tests/fixtures/banked-observation-v1.json" in fixtures
    assert fixtures <= pytest_covered

    xcschemes = {
        path
        for path in tracked
        if path.startswith("app/Gradus.xcodeproj/xcshareddata/xcschemes/")
        and path.endswith(".xcscheme")
    }
    assert xcschemes, "expected tracked xcschemes"
    assert xcschemes <= pytest_covered


def test_asset_catalog_svgs_are_covered_by_swift_legs() -> None:
    """Every Swift leg compiling an asset catalog must hash its tracked SVG assets."""
    tracked = _tracked_files()
    gate_legs = _load_gate_legs()
    legs = gate_legs["legs"]

    mac_svgs = {
        path
        for path in tracked
        if path.startswith("app/GradusMac/") and ".xcassets/" in path and path.endswith(".svg")
    }
    ios_svgs = {
        path
        for path in tracked
        if path.startswith("app/GradusiOS/") and ".xcassets/" in path and path.endswith(".svg")
    }
    all_app_catalog_svgs = {
        path
        for path in tracked
        if path.startswith("app/") and ".xcassets/" in path and path.endswith(".svg")
    }
    assert mac_svgs, "expected tracked SVG assets in app/GradusMac asset catalog"
    assert ios_svgs, "expected tracked SVG assets in app/GradusiOS asset catalog"
    assert all_app_catalog_svgs == mac_svgs | ios_svgs, (
        "unexpected asset-catalog SVG outside GradusMac/GradusiOS; wire its Swift legs too: "
        f"{sorted(all_app_catalog_svgs - (mac_svgs | ios_svgs))}"
    )

    for leg_name in ("mac-unit", "mac-ui", "mac-helpers"):
        covered = _matched_tracked(legs[leg_name]["inputs"], tracked)
        assert mac_svgs <= covered, (
            f"{leg_name} missing GradusMac SVGs: {sorted(mac_svgs - covered)}"
        )

    for leg_name in ("ios-unit", "ios-snapshots", "ios-ipad-ui", "ios-ui"):
        covered = _matched_tracked(legs[leg_name]["inputs"], tracked)
        assert ios_svgs <= covered, (
            f"{leg_name} missing GradusiOS SVGs: {sorted(ios_svgs - covered)}"
        )
