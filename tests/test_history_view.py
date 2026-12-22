"""Tests for the History tab data extraction, navigation, rendering, and live loop."""

from __future__ import annotations

import ast
import math
import pathlib
import threading
from contextlib import contextmanager, nullcontext
from datetime import datetime, timedelta, timezone
from io import StringIO
from types import SimpleNamespace
from unittest.mock import patch

import pytest
from rich.console import Console

from gradus.__main__ import _load_history_state, main
from gradus.history_view import (
    HistoryPoint,
    HistoryState,
    bucket_points,
    build_history_loading_screen,
    build_history_view,
    find_refills,
    handle_history_key,
    load_history_series,
    resolve_selected_row,
    zero_duration_seconds,
)
from gradus.tui_chrome import build_footer, build_header
from gradus.ui import THEME

BASE_TIME = datetime(2026, 8, 20, 12, 0, tzinfo=timezone.utc)


def _capture(renderable: object, *, width: int = 100, color: bool = False) -> str:
    console = Console(
        file=StringIO(),
        theme=THEME,
        force_terminal=True,
        width=width,
        no_color=not color,
        color_system="256" if color else None,
        _environ={"TERM": "xterm-256color"},
    )
    console.print(renderable)
    return console.file.getvalue()


def _record(ts: datetime, providers: list[dict[str, object]]) -> dict[str, object]:
    return {"snapshot": {"updated_at": ts.isoformat(), "providers": providers}}


def _point(minutes_ago: float, percent: float, pace_delta: float | None = 0.0) -> HistoryPoint:
    ts = BASE_TIME - timedelta(minutes=minutes_ago)
    expected = None if pace_delta is None else max(0.0, min(100.0, percent - pace_delta * 100.0))
    return HistoryPoint(ts, percent, pace_delta, expected)


def _twelve_row_seven_day_series() -> dict[tuple[str, str], tuple[HistoryPoint, ...]]:
    rows = [
        ("Claude", "5h"),
        ("Claude", "1w"),
        ("Codex", "5h"),
        ("Codex", "1w"),
        ("Antigravity", "5h"),
        ("Antigravity", "1w"),
        ("Antigravity", "cg5"),
        ("Antigravity", "cg1w"),
        ("OpenCode Go", "5h"),
        ("OpenCode Go", "1w"),
        ("Copilot", "mo"),
        ("Mistral", "API"),
    ]
    series: dict[tuple[str, str], tuple[HistoryPoint, ...]] = {}
    for idx, key in enumerate(rows):
        pts: list[HistoryPoint] = []
        for step in range(84):
            hours_ago = (83 - step) * 2
            pct = float(100 - ((step * 7 + idx * 11) % 105))
            pct = max(0.0, min(100.0, pct))
            delta = 0.1 if pct > 60 else (-0.25 if pct < 25 else 0.0)
            pts.append(_point(hours_ago * 60, pct, delta))
        series[key] = tuple(pts)
    return series


def test_module_import_boundaries() -> None:
    repo = pathlib.Path(__file__).resolve().parents[1] / "gradus"
    chrome_tree = ast.parse((repo / "tui_chrome.py").read_text(encoding="utf-8"))
    ui_tree = ast.parse((repo / "ui.py").read_text(encoding="utf-8"))

    for node in ast.walk(chrome_tree):
        if isinstance(node, ast.ImportFrom) and node.module:
            assert "ui" not in node.module
        if isinstance(node, ast.Import):
            assert all("ui" not in alias.name for alias in node.names)

    for node in ast.walk(ui_tree):
        if isinstance(node, ast.ImportFrom) and node.module:
            assert "history_view" not in node.module
        if isinstance(node, ast.Import):
            assert all("history_view" not in alias.name for alias in node.names)


def test_load_series_naming_order_and_collision_avoidance() -> None:
    t0 = BASE_TIME - timedelta(hours=2)
    t1 = BASE_TIME
    records = [
        _record(
            t1,
            [
                {"name": "Zeta", "windows": [{"id": "alpha_one", "percent_left": 70.0}]},
                {"name": "Vibe Code", "windows": [{"id": "monthly", "percent_left": 55.0}]},
                {"name": "Vibe", "windows": [{"id": "monthly", "percent_left": 85.0}]},
                {"name": "Copilot", "windows": [{"id": "premium", "percent_left": 90.0}]},
                {
                    "name": "Antigravity (Claude)",
                    "windows": [
                        {"id": "five_hour", "percent_left": 60.0},
                        {"id": "weekly", "percent_left": 75.0},
                    ],
                },
                {
                    "name": "Antigravity",
                    "windows": [
                        {"id": "five_hour", "percent_left": 80.0},
                        {"id": "weekly", "percent_left": 95.0},
                    ],
                },
                {"name": "OpenCode Go", "windows": [{"id": "monthly", "percent_left": 40.0}]},
                {"name": "Codex", "windows": [{"id": "weekly", "percent_left": 50.0}]},
                {"name": "Claude", "windows": [{"id": "five_hour", "percent_left": 65.0}]},
                {
                    "name": "Alpha",
                    "windows": [
                        {"id": "alpha_one", "percent_left": 20.0},
                        {"id": "alpha_two", "percent_left": 30.0},
                        {"id": "monthly", "percent_left": 40.0},
                        {"id": "premium", "percent_left": 50.0},
                    ],
                },
            ],
        ),
        _record(t0, [{"name": "Claude", "windows": [{"id": "five_hour", "percent_left": 90.0}]}]),
    ]

    series = load_history_series(records)
    keys = list(series)
    providers = [p for p, _ in keys]
    assert providers[:9] == [
        "Claude",
        "Codex",
        "Antigravity",
        "Antigravity",
        "Antigravity",
        "Antigravity",
        "OpenCode Go",
        "Copilot",
        "Mistral",
    ]
    assert ("Mistral", "API") in series
    assert ("Mistral", "Vibe") in series
    assert ("Antigravity", "cg5") in series
    assert ("Antigravity", "cg1w") in series
    assert ("Zeta", "alpha") in series
    alpha_rows = [lab for p, lab in keys if p == "Alpha"]
    assert len(alpha_rows) == 4
    assert len(set(alpha_rows)) == 4
    # Timestamps sorted ascending even when input records were reverse-ordered.
    claude_pts = series[("Claude", "5h")]
    assert [pt.timestamp for pt in claude_pts] == [t0, t1]


def test_load_series_ignores_malformed_naive_and_invalid_values() -> None:
    records = [
        "not a dict",
        {"snapshot": "bad"},
        {"snapshot": {"updated_at": "2026-08-20T12:00:00", "providers": []}},  # naive
        {
            "snapshot": {
                "updated_at": "2026-08-20T12:00:00+00:00",
                "providers": [
                    "bad",
                    {"name": "", "windows": [{"id": "five_hour", "percent_left": 50.0}]},
                    {
                        "name": "Codex",
                        "windows": [
                            {"id": "five_hour", "percent_left": math.nan},
                            {"id": "five_hour", "percent_left": -1.0},
                            {"id": "five_hour", "percent_left": 101.0},
                            {"id": "five_hour", "percent_left": True},
                            {"id": "weekly", "percent_left": 42.0, "pace_delta": "bad"},
                        ],
                    },
                ],
            }
        },
    ]
    series = load_history_series(records)  # type: ignore[arg-type]
    assert list(series) == [("Codex", "1w")]
    pt = series[("Codex", "1w")][0]
    assert pt.percent_left == 42.0
    assert pt.pace_delta is None
    assert pt.expected_remaining is None


def test_bucket_minimum_zero_duration_and_refills() -> None:
    end = BASE_TIME
    start = end - timedelta(hours=10)
    pts = [
        HistoryPoint(start + timedelta(minutes=10), 80.0, 0.0, 80.0),
        HistoryPoint(start + timedelta(minutes=20), 25.0, -0.2, 45.0),
        HistoryPoint(start + timedelta(minutes=30), 60.0, 0.0, 60.0),
    ]
    buckets = bucket_points(pts, start, end, 10)
    assert buckets[0] is not None
    assert buckets[0].percent_left == 25.0
    assert all(cell is None for cell in buckets[1:])

    zero_pts = [
        HistoryPoint(BASE_TIME - timedelta(minutes=100), 0.0, -0.5, 50.0),
        HistoryPoint(BASE_TIME - timedelta(minutes=80), 0.0, -0.5, 50.0),  # +20m counted
        HistoryPoint(BASE_TIME - timedelta(minutes=40), 0.0, -0.5, 50.0),  # 40m gap ignored
        HistoryPoint(BASE_TIME - timedelta(minutes=10), 0.0, -0.5, 50.0),  # +30m exact counted
    ]
    assert zero_duration_seconds(zero_pts) == 50 * 60

    refill_pts = [
        _point(60, 20.0),
        _point(50, 24.0),  # +4 rise: not a refill
        _point(40, 100.0),  # refill 1 (unused 24%)
        _point(30, 10.0),
        _point(20, 15.0),  # +5 rise: refill 2 (unused 10%)
    ]
    refills = find_refills(refill_pts)
    assert len(refills) == 2
    avg_unused = sum(a.percent_left for a, _ in refills) / len(refills)
    assert avg_unused == pytest.approx(17.0)
    rendered = _capture(
        build_history_view(
            {("Codex", "5h"): tuple(refill_pts)}, "ok", BASE_TIME, width=100, height=24
        )
    )
    assert "↻ 2 refills" in rendered
    assert "17% unused (avg)" in rendered


def test_navigation_zoom_cursor_selection_clamping_and_vanishing_row() -> None:
    series = {
        ("Claude", "5h"): (_point(60, 0.0), _point(10, 0.0)),
        ("Codex", "5h"): (_point(60, 50.0), _point(10, 35.0)),
        ("Codex", "1w"): (_point(60, 80.0), _point(10, 80.0)),
    }
    # Default skips 0% and picks lowest non-zero row.
    assert resolve_selected_row(series, None) == ("Codex", "5h")
    # If all rows are 0%, falls back to first row.
    all_zero = {
        ("Claude", "5h"): (_point(10, 0.0),),
        ("Codex", "5h"): (_point(10, 0.0),),
    }
    assert resolve_selected_row(all_zero, None) == ("Claude", "5h")

    state = HistoryState()
    state = handle_history_key(state, "z", series, BASE_TIME, 100)
    assert state.zoom == "24 hours"
    state = handle_history_key(state, "Z", series, BASE_TIME, 100)
    assert state.zoom == "3 days"
    state = handle_history_key(state, "z", series, BASE_TIME, 100)
    assert state.zoom == "7 days"

    # Clamped up/down without wrapping.
    state = handle_history_key(state, "up", series, BASE_TIME, 100)
    assert state.selected == ("Claude", "5h")
    state = handle_history_key(state, "K", series, BASE_TIME, 100)
    assert state.selected == ("Claude", "5h")
    state = handle_history_key(state, "down", series, BASE_TIME, 100)
    state = handle_history_key(state, "J", series, BASE_TIME, 100)
    state = handle_history_key(state, "down", series, BASE_TIME, 100)
    assert state.selected == ("Codex", "1w")

    # Cursor moves left from "now", returns to "now" on right or n.
    assert state.cursor is None
    state = handle_history_key(state, "left", series, BASE_TIME, 100)
    assert state.cursor is not None
    left_once = state.cursor
    state = handle_history_key(state, "H", series, BASE_TIME, 100)
    assert state.cursor is not None and state.cursor < left_once
    state = handle_history_key(state, "right", series, BASE_TIME, 100)
    assert state.cursor == left_once
    state = handle_history_key(state, "L", series, BASE_TIME, 100)
    assert state.cursor is None
    state = handle_history_key(state, "left", series, BASE_TIME, 100)
    state = handle_history_key(state, "N", series, BASE_TIME, 100)
    assert state.cursor is None

    # Vanishing row falls back cleanly.
    shrunk = {k: v for k, v in series.items() if k != ("Codex", "1w")}
    assert resolve_selected_row(shrunk, state.selected) == ("Codex", "5h")


def test_empty_corrupt_single_sample_empty_range_and_empty_cursor_bucket() -> None:
    empty = _capture(build_history_view({}, "empty", BASE_TIME, width=100, height=24))
    assert "No history yet" in empty
    assert "Each refresh adds a point. The first chart appears after two refreshes." in empty

    corrupt_empty = _capture(build_history_view({}, "corrupt", BASE_TIME, width=100, height=24))
    assert "History could not be read. New refreshes will start a new record." in corrupt_empty

    single = {("Codex", "5h"): (_point(0, 75.0, 0.05),)}
    corrupt_partial = _capture(
        build_history_view(single, "corrupt", BASE_TIME, width=100, height=24)
    )
    assert "Some older history could not be read. Showing the rest." in corrupt_partial
    assert "75% left" in corrupt_partial

    # Window with samples older than the 24h range shows dots, "-", and "No data in this range.".
    mixed = {
        ("Claude", "5h"): (_point(0, 80.0, 0.1),),
        ("Codex", "5h"): (_point(60 * 48, 50.0, 0.0),),
    }
    state = HistoryState(selected=("Codex", "5h"), cursor=None, zoom="24 hours")
    out = _capture(build_history_view(mixed, "ok", BASE_TIME, state, width=100, height=24))
    assert "No data in this range." in out
    assert "·" in out
    assert "-" in out

    # Cursor on an empty column shows time and "No data" without crashing.
    sparse = {("Claude", "5h"): (_point(0, 80.0, 0.1),)}
    empty_cur = HistoryState(
        selected=("Claude", "5h"), cursor=BASE_TIME - timedelta(hours=12), zoom="24 hours"
    )
    cursor_out = _capture(
        build_history_view(sparse, "ok", BASE_TIME, empty_cur, width=100, height=24)
    )
    assert "No data" in cursor_out

    # Loading screen and refresh header.
    loading = _capture(build_history_loading_screen(2.4, width=80, height=20))
    assert "Loading history… 2.4s" in loading
    refreshing = _capture(
        build_history_view(single, "ok", BASE_TIME, width=100, height=24, refresh_elapsed=1.2)
    )
    assert "refreshing 1.2s" in refreshing
    assert "updated " not in refreshing


@pytest.mark.parametrize("width", [32, 49, 50, 69, 70, 80, 100, 160])
@pytest.mark.parametrize("height", [16, 24, 30, 50])
def test_layout_sweep_never_wraps_or_exceeds_dimensions(width: int, height: int) -> None:
    series = _twelve_row_seven_day_series()
    state = HistoryState(selected=("Antigravity", "cg5"), cursor=None, zoom="7 days")
    rendered = _capture(
        build_history_view(series, "ok", BASE_TIME, state, width=width, height=height),
        width=width,
    )
    lines = rendered.splitlines()
    assert len(lines) <= height
    assert all(len(line) <= width for line in lines)
    if width < 50:
        assert "at 0%" not in rendered
    else:
        assert "at 0%" in rendered
    if width < 70:
        assert "is on pace" not in rendered


def test_color_render_healthy_behind_zero_and_bold_theme_styles() -> None:
    series = {
        ("Claude", "5h"): (_point(60, 80.0, 0.0), _point(0, 80.0, 0.0)),  # on-pace -> green
        ("Codex", "5h"): (_point(60, 20.0, -0.35), _point(0, 20.0, -0.35)),  # behind -> red
        ("Copilot", "mo"): (_point(60, 0.0, -0.5), _point(0, 0.0, -0.5)),  # 0% -> text.red
    }
    state = HistoryState(selected=("Codex", "5h"), cursor=None, zoom="24 hours")
    colored = _capture(
        build_history_view(series, "ok", BASE_TIME, state, width=100, height=24),
        width=100,
        color=True,
    )
    green_code = THEME.styles["history.green"].color.number
    red_strip_code = THEME.styles["history.red"].color.number
    red_text_code = THEME.styles["text.red"].color.number
    codex_code = THEME.styles["accent.codex"].color.number

    assert f"38;5;{green_code}m" in colored
    assert f"38;5;{red_strip_code}m" in colored
    assert f"38;5;{red_text_code}m" in colored
    assert f"\x1b[1;38;5;{codex_code}mCodex" in colored


def test_chrome_header_and_footer_fit_narrow_width() -> None:
    header = _capture(build_header("History", 32, "updated 12:34"), width=32).rstrip("\n")
    assert len(header) <= 32
    assert "History" in header
    footer = _capture(
        build_footer([("↑↓", "window"), ("←→", "time"), ("q", "quit")], width=32), width=32
    ).rstrip("\n")
    assert len(footer) <= 32


class _FakeLive:
    def __enter__(self):
        return self

    def __exit__(self, *_a):
        return False

    def update(self, *_a, **_kw):
        return None

    def refresh(self):
        return None


@contextmanager
def _live_loop(tmp_path, stdin, fake_select):
    """Patch main() so its live loop runs on scripted keys and touches no real state."""
    canonical = ([], BASE_TIME)
    args = SimpleNamespace(
        history_at=None,
        verify_refresh_health=False,
        refresh_snapshot=False,
        json=False,
        once=False,
        debug=False,
        providers=None,
        interval=5,
    )
    with (
        patch("gradus.__main__.parse_args", return_value=args),
        patch("gradus.__main__._TUI_SETTINGS_PATH", tmp_path / "tui-settings.json"),
        patch("gradus.__main__._setup_logging"),
        patch("gradus.__main__._load_config", return_value={}),
        patch("gradus.__main__.os.getcwd", return_value="."),
        patch("gradus.__main__.sys.stdin", stdin),
        patch("gradus.__main__.select.select", side_effect=fake_select),
        patch("gradus.__main__._cbreak_mode", return_value=nullcontext()),
        patch("gradus.__main__.Live", return_value=_FakeLive()),
        patch("gradus.__main__._canonical_or_refresh", return_value=canonical),
        patch("gradus.__main__._read_canonical_snapshots", return_value=canonical),
        patch("gradus.__main__._snapshot_signature", return_value=(1, 1)),
    ):
        yield


def test_live_loop_preserves_history_state_across_tab_toggles(tmp_path) -> None:
    series = {
        ("Claude", "5h"): (_point(60, 90.0, 0.1), _point(0, 80.0, 0.1)),
        ("Codex", "5h"): (_point(60, 70.0, 0.0), _point(0, 60.0, 0.0)),
        ("Copilot", "mo"): (_point(60, 50.0, 0.0), _point(0, 40.0, 0.0)),
    }
    loaded = threading.Event()
    seen_states: list[HistoryState] = []

    def fake_read_history():
        loaded.set()
        return series, "ok"

    real_build = build_history_view

    def spy_build(ser, status, updated_at, state=HistoryState(), **kwargs):
        seen_states.append(state)
        return real_build(ser, status, updated_at, state, **kwargs)

    script = iter(("t", "k", "z", "t", "t", "q"))
    step = 0

    def fake_select(rlist, _w, _x, _timeout):
        nonlocal step
        step += 1
        if step == 2:
            loaded.wait(timeout=2.0)
            # Yield once so finish_history_load runs on the completed future.
            return ([], [], [])
        return (rlist, [], [])

    stdin = SimpleNamespace(isatty=lambda: True, read=lambda _n: next(script))
    with (
        _live_loop(tmp_path, stdin, fake_select),
        patch("gradus.__main__._read_tui_history", side_effect=fake_read_history),
        patch("gradus.__main__.build_history_view", side_effect=spy_build),
        patch("gradus.__main__.build_dashboard"),
    ):
        assert main() is None

    # Default selection was ("Copilot", "mo") (lowest > 0); "k" moved up to ("Codex", "5h")
    # and "z" switched zoom to "24 hours". Toggling back to Now and returning kept that state.
    assert seen_states[-1] == HistoryState(selected=("Codex", "5h"), cursor=None, zoom="24 hours")

    # The window and zoom also survive a relaunch.
    with patch("gradus.__main__._TUI_SETTINGS_PATH", tmp_path / "tui-settings.json"):
        assert _load_history_state() == HistoryState(selected=("Codex", "5h"), zoom="24 hours")


@pytest.mark.parametrize("width", [72, 80, 100])
def test_footer_labels_match_what_keys_do(width: int) -> None:
    series = {("Codex", "5h"): (_point(60, 70.0, 0.0), _point(0, 60.0, 0.0))}

    def footer(state: HistoryState) -> str:
        view = build_history_view(series, "ok", BASE_TIME, state, width=width, height=30)
        return _capture(view, width=width).rstrip().splitlines()[-1]

    latest = footer(HistoryState())
    assert "t Now" in latest and "r refresh" in latest and "q quit" in latest
    assert "back to" not in latest and "n latest" not in latest
    moved = footer(HistoryState(cursor=BASE_TIME - timedelta(days=2), zoom="24 hours"))
    assert "n latest" in moved and "t Now" in moved and "q quit" in moved


def test_history_reports_failed_refresh() -> None:
    view = build_history_view({}, "ok", BASE_TIME, width=80, height=20, refresh_failed=True)
    assert "refresh failed" in _capture(view, width=80)


@pytest.mark.parametrize("outcome", [RuntimeError("boom"), 1])
def test_failed_manual_refresh_keeps_the_app_open_and_says_so(tmp_path, outcome) -> None:
    keys = iter(("r", "q"))
    failed_shown = threading.Event()
    pressed_refresh = False

    def fake_select(rlist, _w, _x, _timeout):
        nonlocal pressed_refresh
        if not pressed_refresh:
            pressed_refresh = True
            return (rlist, [], [])
        return (rlist, [], []) if failed_shown.is_set() else ([], [], [])

    def spy_dashboard(*_args, refresh_failed=False, **_kwargs):
        if refresh_failed:
            failed_shown.set()

    stdin = SimpleNamespace(isatty=lambda: True, read=lambda _n: next(keys))
    refresh = {"side_effect": outcome} if isinstance(outcome, Exception) else {"return_value": 1}
    with (
        _live_loop(tmp_path, stdin, fake_select),
        patch("gradus.__main__._refresh_snapshot_once", **refresh),
        patch("gradus.__main__.build_dashboard", side_effect=spy_dashboard),
    ):
        assert main() is None
    assert failed_shown.is_set()


def test_short_window_says_which_rows_are_showing() -> None:
    series = _twelve_row_seven_day_series()
    short = _capture(build_history_view(series, "ok", BASE_TIME, width=80, height=16), width=80)
    tall = _capture(build_history_view(series, "ok", BASE_TIME, width=80, height=40), width=80)
    assert " of 12" in short
    assert " of 12" not in tall


@pytest.mark.parametrize(
    "width,status", [(100, "ok"), (60, "ok"), (60, "corrupt"), (34, "corrupt")]
)
def test_very_short_window_keeps_the_footer(width: int, status: str) -> None:
    series = _twelve_row_seven_day_series()
    for height in range(3, 13):
        view = build_history_view(series, status, BASE_TIME, width=width, height=height)
        lines = _capture(view, width=width).rstrip("\n").splitlines()
        assert len(lines) <= height
        assert "q quit" in lines[-1]
