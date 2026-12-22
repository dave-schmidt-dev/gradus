"""History tab data extraction, navigation state, and Rich rendering."""

from __future__ import annotations

import math
import textwrap
from collections import Counter, defaultdict
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, replace
from datetime import datetime, timedelta

from rich.console import Group
from rich.style import Style
from rich.text import Text

from . import ui
from .snapshot import percent_is_valid
from .tui_chrome import build_footer, build_header

ZOOM_OPTIONS: tuple[str, ...] = ("7 days", "24 hours", "3 days")
_ZOOMS = {"7 days": (168, "7d"), "3 days": (72, "3d"), "24 hours": (24, "24h")}
_PROVIDER_ORDER = ("Claude", "Codex", "Antigravity", "OpenCode Go", "Copilot", "Mistral")
_WINDOW_ORDER = ("5h", "1w", "mo", "cg5", "cg1w", "API", "Vibe")
_WINDOW_LABELS = {"five_hour": "5h", "weekly": "1w", "monthly": "mo", "premium": "mo"}
_MISTRAL_LABELS = {entry_name: label for entry_name, _, label in ui.MISTRAL_BARS}
_BLOCKS = " ▁▂▃▄▅▆▇█"
_LEFT, _SIDE = 20, 22


@dataclass(frozen=True, slots=True)
class HistoryPoint:
    """One safe journal observation for a provider/window series."""

    timestamp: datetime
    percent_left: float
    pace_delta: float | None
    expected_remaining: float | None


@dataclass(frozen=True, slots=True)
class HistoryState:
    """Persistent navigation state for the History tab."""

    selected: tuple[str, str] | None = None
    cursor: datetime | None = None
    zoom: str = "7 days"


HistorySeries = Mapping[tuple[str, str], tuple[HistoryPoint, ...]]


def _text(content: str = "", style: str | Style | None = None) -> Text:
    return Text(content, style=style or "", no_wrap=True, overflow="crop")


def _bold(style_name: str) -> Style:
    return Style(bold=True) + ui.THEME.styles[style_name]


def _local(dt: datetime) -> datetime:
    return dt.astimezone() if dt.tzinfo is not None and dt.utcoffset() is not None else dt


def _clip(text: str, width: int) -> str:
    if width <= 0:
        return ""
    return text if len(text) <= width else (text[:1] if width == 1 else text[: width - 1] + "…")


def _tone(percent_left: float, pace_delta: float | None, *, history: bool = False) -> str:
    suffix = ui._style_for_signal(percent_left, pace_delta).rsplit(".", 1)[-1]
    tone = suffix if suffix in ("green", "yellow", "orange", "red") else "green"
    return "green" if history and tone == "yellow" else tone


def _plot_width(width: int) -> int:
    """Columns shared by the sparklines, the chart, and the time cursor."""
    return max(1, width - _LEFT - (_SIDE if width >= 70 else 21 if width >= 50 else 6))


def _time_to_col(ts: datetime, start: datetime, end: datetime, plot_w: int) -> int:
    span = (end - start).total_seconds()
    if span <= 0 or plot_w <= 1:
        return 0
    return max(0, min(plot_w - 1, int((ts - start).total_seconds() / span * plot_w)))


def _col_to_time(col: int, start: datetime, end: datetime, plot_w: int) -> datetime:
    span = (end - start).total_seconds()
    if span <= 0 or plot_w <= 0:
        return end
    return start + timedelta(seconds=(max(0, min(plot_w - 1, col)) + 0.5) * span / plot_w)


def load_history_series(
    records: Sequence[Mapping[str, object]],
) -> dict[tuple[str, str], tuple[HistoryPoint, ...]]:
    """Extract all valid provider/window series in a single pass over ``records``."""
    collected: dict[tuple[str, str], list[HistoryPoint]] = defaultdict(list)
    for rec in records:
        snap = rec.get("snapshot") if isinstance(rec, Mapping) else None
        if not isinstance(snap, Mapping):
            continue
        raw_ts, providers = snap.get("updated_at"), snap.get("providers")
        if not (isinstance(raw_ts, str) and isinstance(providers, list)):
            continue
        try:
            ts = datetime.fromisoformat(raw_ts.replace("Z", "+00:00"))
        except (TypeError, ValueError, OverflowError):
            continue
        if ts.tzinfo is None or ts.utcoffset() is None:
            continue
        for entry in (e for e in providers if isinstance(e, Mapping)):
            name, windows = entry.get("name"), entry.get("windows")
            if not (isinstance(name, str) and name and isinstance(windows, list)):
                continue
            for win in (w for w in windows if isinstance(w, Mapping)):
                wid, pct = win.get("id"), win.get("percent_left")
                if not (isinstance(wid, str) and wid and percent_is_valid(pct)):
                    continue
                d = win.get("pace_delta")
                ok = isinstance(d, (int, float)) and not isinstance(d, bool)
                delta = float(d) if ok and math.isfinite(float(d)) else None
                val = float(pct)
                pt = HistoryPoint(ts, val, delta, ui._expected_remaining(val, delta))
                collected[(name, wid)].append(pt)

    if not collected:
        return {}
    raw_keys, ag_labels = list(collected), {"five_hour": "cg5", "weekly": "cg1w"}
    base = {
        (n, w): ("Antigravity", ag_labels.get(w, w[:5]))
        if n == "Antigravity (Claude)"
        else ("Mistral", _MISTRAL_LABELS[n])
        if n in _MISTRAL_LABELS
        else (n, _WINDOW_LABELS.get(w, w[:5]))
        for n, w in raw_keys
    }
    counts = Counter(base.values())
    used: dict[str, set[str]] = defaultdict(set)
    for (p, lab), c in counts.items():
        if c == 1:
            used[p].add(lab)
    mapped: dict[tuple[str, str], tuple[str, str]] = {}
    seq: dict[tuple[str, str], int] = defaultdict(lambda: 1)
    for rk, (p, lab) in base.items():
        if counts[(p, lab)] == 1:
            mapped[rk] = (p, lab)
            continue
        num = seq[(p, lab)]
        while (cand := f"{lab[: max(1, 5 - len(str(num)))]}{num}") in used[p]:
            num += 1
        used[p].add(cand)
        mapped[rk], seq[(p, lab)] = (p, cand), num + 1

    seen = {k: i for i, k in enumerate(raw_keys)}

    def sort_key(rk: tuple[str, str]) -> tuple[int, str, int, int]:
        p, lab = mapped[rk]
        pr = _PROVIDER_ORDER.index(p) if p in _PROVIDER_ORDER else len(_PROVIDER_ORDER)
        wr = _WINDOW_ORDER.index(lab) if lab in _WINDOW_ORDER else len(_WINDOW_ORDER)
        return (pr, "" if p in _PROVIDER_ORDER else p.lower(), wr, seen[rk])

    return {
        mapped[k]: tuple(sorted(collected[k], key=lambda pt: pt.timestamp))
        for k in sorted(raw_keys, key=sort_key)
    }


def resolve_selected_row(
    series: HistorySeries, selected: tuple[str, str] | None
) -> tuple[str, str] | None:
    """Resolve the active row, falling back to the lowest non-zero row else first."""
    if not series:
        return None
    if selected in series:
        return selected
    live = [(p[-1].percent_left, k) for k, p in series.items() if p and p[-1].percent_left > 0]
    return min(live, key=lambda item: item[0])[1] if live else next(iter(series))


def handle_history_key(
    state: HistoryState, key: str, series: HistorySeries, now: datetime, width: int
) -> HistoryState:
    """Apply one History-tab keypress and return the updated immutable state."""
    lo = key.lower()
    if lo == "z":
        idx = ZOOM_OPTIONS.index(state.zoom) if state.zoom in ZOOM_OPTIONS else 0
        return replace(state, zoom=ZOOM_OPTIONS[(idx + 1) % len(ZOOM_OPTIONS)])
    if lo == "n":
        return replace(state, cursor=None)
    if lo in ("up", "k", "down", "j"):
        keys = list(series)
        if not keys:
            return state
        cur = resolve_selected_row(series, state.selected)
        idx = keys.index(cur) if cur in keys else 0
        nxt = max(0, idx - 1) if lo in ("up", "k") else min(len(keys) - 1, idx + 1)
        return replace(state, selected=keys[nxt])
    if lo in ("left", "h", "right", "l"):
        pw = _plot_width(width)
        latest = max((pts[-1].timestamp for pts in series.values() if pts), default=None)
        end = _local(latest or now)
        hours = _ZOOMS.get(state.zoom, (168, "7d"))[0]
        start = _local(end - timedelta(hours=hours))
        step = -1 if lo in ("left", "h") else 1
        if step > 0 and state.cursor is None:
            return state
        if pw <= 1:
            return replace(state, cursor=_col_to_time(0, start, end, 1) if step < 0 else None)
        cur_c = (
            pw - 1 if state.cursor is None else _time_to_col(_local(state.cursor), start, end, pw)
        )
        nxt_c = max(0, cur_c + step)
        new_c = None if nxt_c >= pw - 1 else _col_to_time(nxt_c, start, end, pw)
        return replace(state, cursor=new_c)
    return state


def bucket_points(
    points: Sequence[HistoryPoint], start: datetime, end: datetime, width: int
) -> list[HistoryPoint | None]:
    """Bucket observations into ``width`` columns, keeping the lowest percent per column."""
    buckets: list[HistoryPoint | None] = [None] * max(0, width)
    span = (end - start).total_seconds()
    if span > 0 and width > 0:
        for pt in points:
            off = (pt.timestamp - start).total_seconds()
            if 0 <= off <= span:
                col = min(width - 1, int(off / span * width))
                if buckets[col] is None or pt.percent_left < buckets[col].percent_left:
                    buckets[col] = pt
    return buckets


def find_refills(points: Sequence[HistoryPoint]) -> list[tuple[HistoryPoint, HistoryPoint]]:
    """Return consecutive point pairs where remaining percent rose by 5 points or more."""
    return [(a, b) for a, b in zip(points, points[1:]) if b.percent_left - a.percent_left >= 5.0]


def zero_duration_seconds(points: Sequence[HistoryPoint]) -> float:
    """Sum time spent at 0% between consecutive samples, ignoring gaps over 30 minutes."""
    total = 0.0
    for a, b in zip(points, points[1:]):
        if a.percent_left <= 0 and b.percent_left <= 0:
            gap = (b.timestamp - a.timestamp).total_seconds()
            if 0 < gap <= 1800.0:
                total += gap
    return total


def _build_axis(start: datetime, end: datetime, plot_w: int, hours: int) -> str:
    cells, span = [" "] * plot_w, (end - start).total_seconds()
    step = timedelta(days=1) if hours > 30 else timedelta(hours=4 if plot_w > 50 else 6)
    fmt = ("%a %-d" if plot_w >= 56 else "%a") if hours > 30 else "%H:%M"
    tick, next_free = start.replace(hour=0, minute=0, second=0, microsecond=0), 0
    while span > 0 and plot_w > 0 and tick < end:
        if tick >= start:
            col, label = (
                int((tick - start).total_seconds() / span * plot_w),
                "╵" + tick.strftime(fmt),
            )
            if col >= next_free and col + len(label) <= plot_w:
                cells[col : col + len(label)] = list(label)
                next_free = col + len(label) + 1
        tick += step
    return "".join(cells)


def build_history_loading_screen(
    elapsed_seconds: float = 0.0,
    *,
    width: int = 100,
    height: int = 30,
    refresh_elapsed: float | None = None,
) -> Group:
    """Build the first-load screen while the history journal is read off-thread."""
    right = f"refreshing {refresh_elapsed:.1f}s" if refresh_elapsed is not None else "loading"
    keys = [("t", "Now"), ("q", "quit")]
    msg = _clip(f"Loading history… {elapsed_seconds:.1f}s", width)
    lines = [build_header("History", width, right), Text(""), _text(msg, "text.cyan")]
    return Group(*[*lines, Text(""), build_footer(keys, width=width)][: max(1, height)])


def build_history_view(
    series: HistorySeries,
    status: str,
    updated_at: datetime,
    state: HistoryState = HistoryState(),
    *,
    width: int = 100,
    height: int = 30,
    refresh_elapsed: float | None = None,
    refresh_failed: bool = False,
) -> Group:
    """Render the History tab with shared-axis sparklines and selected-row chart."""
    latest = max((pts[-1].timestamp for pts in series.values() if pts), default=None)
    end = _local(latest or updated_at)
    right = f"updated {end.strftime('%H:%M')}"
    if refresh_failed:
        right = "refresh failed"
    if refresh_elapsed is not None:
        right = f"refreshing {refresh_elapsed:.1f}s"
    if not series:
        lines: list[Text] = [build_header("History", width, right), Text("")]
        ww = max(1, width)
        if status == "corrupt":
            msg = "History could not be read. New refreshes will start a new record."
            lines.extend(_text(p, "text.yellow") for p in textwrap.wrap(msg, width=ww))
        else:
            detail = "Each refresh adds a point. The first chart appears after two refreshes."
            lines.append(_text(_clip("No history yet", width), _bold("text.ink")))
            lines.extend(_text(p, "text.muted") for p in textwrap.wrap(detail, width=ww))
        keys = [("r", "refresh"), ("t", "Now"), ("q", "quit")]
        if len(lines) + 2 <= height:
            lines.append(Text(""))
        return Group(*[*lines, build_footer(keys, width=width)][: max(1, height)])

    zoom = state.zoom if state.zoom in _ZOOMS else "7 days"
    hours, short = _ZOOMS[zoom]
    start = _local(end - timedelta(hours=hours))
    keys, sel_key = list(series), resolve_selected_row(series, state.selected)
    assert sel_key is not None
    has_warn, show_side, show_extra = status == "corrupt", width >= 70, width >= 50
    plot_w = _plot_width(width)
    fixed, min_rows = 5 + int(has_warn) + int(not show_side), min(len(keys), 3)
    spare = height - fixed - min_rows - 6
    budget = max(0, height - fixed - max(0, min(3, spare)))
    chart_min = min(6, max(1, budget - min_rows))
    vis_rows = min(len(keys), max(min_rows, budget - chart_min))
    chart_rows = max(chart_min, min(16, budget - vis_rows))

    lines = [build_header("History", width, right)]
    if has_warn:
        warn = "Some older history could not be read. Showing the rest."
        lines.append(_text(_clip(warn, width), "text.yellow"))
    if spare >= 3:
        lines.append(Text(""))

    rng = f"Last {zoom}"
    if len(rng) > plot_w:
        rng = _clip(zoom if len(zoom) <= plot_w else short, plot_w)
    extra = f"{'low':>6}{'at 0%':>9}" if show_extra else ""
    first = max(0, min(keys.index(sel_key) - vis_rows // 2, len(keys) - vis_rows))
    position = f"{first + 1}-{first + vis_rows} of {len(keys)}" if vis_rows < len(keys) else ""
    lines.append(_text(f"{position:<{_LEFT}}{rng:<{plot_w}}{'now':>6}{extra}", "text.muted"))

    vis_keys = keys[first : first + vis_rows] if vis_rows < len(keys) else keys
    in_range = {k: [p for p in series[k] if p.timestamp >= start] for k in vis_keys}
    in_range.setdefault(sel_key, [p for p in series[sel_key] if p.timestamp >= start])

    prev_prov: str | None = None
    for k in vis_keys:
        prov, lab = k
        pts, on, row = in_range[k], k == sel_key, _text()
        ptxt = _clip(prov, 11) if prov != prev_prov else ""
        row.append(f"{ptxt:<12}", style=_bold(ui.ACCENT_STYLES.get(prov, "accent.gemini")))
        row.append("› " if on else "  ", style=_bold("text.cyan"))
        row.append(f"{_clip(lab, 5):<6}", style=_bold("text.cyan") if on else "text.muted")
        for pt in bucket_points(pts, start, end, plot_w):
            if pt is None:
                row.append("·", style="history.rule")
            elif pt.percent_left <= 0:
                row.append("▁", style="text.red")
            else:
                g = _BLOCKS[max(1, min(7, round(pt.percent_left * 7 / 100)))]
                st = f"history.{_tone(pt.percent_left, pt.pace_delta, history=True)}"
                row.append(g, style=st)
        if not pts:
            dashes = f"{'-':>6}{'-':>6}{'-':>9}" if show_extra else f"{'-':>6}"
            row.append(dashes, style="text.muted")
        else:
            last, low, zs = pts[-1], min(p.percent_left for p in pts), zero_duration_seconds(pts)
            now_s = f"{ui._percent_str(last.percent_left)}%"
            now_st = _bold(f"text.{_tone(last.percent_left, last.pace_delta)}")
            row.append(f"{now_s:>6}", style=now_st)
            if show_extra:
                low_s, h = f"{ui._percent_str(low)}%", int(zs // 3600)
                dur_s = "-" if zs < 60 else f"{int(zs // 60)}m" if h < 1 else f"{h}h"
                if h >= 24:
                    dur_s = f"{h // 24}d {h % 24}h"
                row.append(f"{low_s:>6}", style="text.red" if low <= 0 else "text.muted")
                row.append(f"{dur_s:>9}", style="text.red" if zs >= 60 else "text.muted")
        lines.append(row)
        prev_prov = prov

    lines.append(_text(" " * _LEFT + _build_axis(start, end, plot_w, hours), "text.muted"))
    if spare >= 1:
        lines.append(Text(""))

    sel_pts, live = in_range[sel_key], state.cursor is None
    sel_bkt = bucket_points(sel_pts, start, end, plot_w)
    if live:
        cur, cur_pt, cur_t = plot_w - 1, (sel_pts[-1] if sel_pts else None), end
    else:
        assert state.cursor is not None
        cur = _time_to_col(_local(state.cursor), start, end, plot_w)
        cur_pt = sel_bkt[cur] if cur < len(sel_bkt) else None
        cur_t = _local(cur_pt.timestamp) if cur_pt else _col_to_time(cur, start, end, plot_w)

    refills = find_refills(sel_pts)
    head = "Latest" if live else cur_t.strftime("%a %b %-d %H:%M")
    side: list[tuple[str, str | Style]] = [(head, _bold("text.ink"))]
    if cur_pt is None:
        side.append(("No data", "text.muted"))
    else:
        tn = _tone(cur_pt.percent_left, cur_pt.pace_delta)
        side.append((f"{ui._percent_str(cur_pt.percent_left)}% left", _bold(f"text.{tn}")))
        if cur_pt.expected_remaining is not None:
            exp_s = f"{ui._percent_str(cur_pt.expected_remaining)}% is on pace"
            d = cur_pt.percent_left - cur_pt.expected_remaining
            pace = f"{abs(d):.0f}% {'ahead' if d > 0 else 'behind'}" if abs(d) >= 1 else "on pace"
            side.extend([(exp_s, "history.pace"), (pace, f"text.{tn}")])
    side.append(("", ""))
    if refills:
        avg = sum(prev.percent_left for prev, _ in refills) / len(refills)
        pl, av = ("s", " (avg)") if len(refills) > 1 else ("", "")
        side.append((f"↻ {len(refills)} refill{pl}", "text.ink"))
        side.append((f"{ui._percent_str(avg)}% unused{av}", "text.muted"))
    else:
        side.append(("No refills", "text.muted"))

    chart_side = [x for x in side if x[0]] if show_side and len(side) > chart_rows else side
    pace_fg, mid, no_data = (
        ui.THEME.styles["history.pace"].color,
        chart_rows // 2,
        "No data in this range.",
    )
    for r in range(chart_rows):
        lo, hi = 100.0 * (chart_rows - 1 - r) / chart_rows, 100.0 * (chart_rows - r) / chart_rows
        ylab = {0: "100%", mid: "50%", chart_rows - 1: "0%"}.get(r, "")
        if not sel_pts and r == mid and plot_w < len(no_data):
            pad = max(0, min(_LEFT, width - len(no_data)))
            lines.append(_text(" " * pad + _clip(no_data, width - pad), "text.muted"))
            continue
        cline = _text(f"{ylab:>{_LEFT - 2}} ", "text.muted")
        cline.append("┤" if ylab else "│", style="history.rule")
        if not sel_pts:
            msg = f"{no_data:<{plot_w}}" if r == mid else " " * plot_w
            cline.append(msg, style="text.muted" if r == mid else None)
        else:
            for col, pt in enumerate(sel_bkt):
                if pt is None:
                    cline.append("│" if col == cur and not live else " ", style="text.muted")
                    continue
                tn = _tone(pt.percent_left, pt.pace_delta, history=True)
                v, exp = pt.percent_left, pt.expected_remaining
                if v <= 0 and r == chart_rows - 1:
                    ch, st, bg_k = "▁", "text.red", None
                elif v >= hi:
                    st = f"text.{tn}" if col == cur and not live else f"history.{tn}"
                    ch, bg_k = "█", st
                elif v > lo:
                    idx = max(1, min(8, round((v - lo) / (hi - lo) * 8)))
                    ch, st, bg_k = _BLOCKS[idx], f"history.{tn}", None
                elif col == cur and not live:
                    ch, st, bg_k = "│", "text.muted", None
                else:
                    ch, st, bg_k = " ", None, None
                if exp is not None and lo <= exp < hi + (1e-6 if r == 0 else 0.0):
                    f = (min(exp, 99.99) - lo) / (hi - lo)
                    pch = "▔" if f > 0.67 else "─" if f > 0.33 else "▁"
                    bg = ui.THEME.styles[bg_k].color if bg_k else None
                    cline.append(pch, style=Style(color=pace_fg, bgcolor=bg))
                else:
                    cline.append(ch, style=st)
        if show_side and r < len(chart_side) and chart_side[r][0]:
            cline.append("  ")
            cline.append(_clip(chart_side[r][0], _SIDE - 2), style=chart_side[r][1] or None)
        lines.append(cline)

    markers, span = [" "] * plot_w, (end - start).total_seconds()
    for prev, _ in refills:
        off = (prev.timestamp - start).total_seconds()
        if 0 <= off <= span:
            markers[min(plot_w - 1, int(off / span * plot_w))] = "↻"
    mk = _text(" " * _LEFT)
    for col, ch in enumerate(markers):
        st = _bold("text.ink") if col == cur else "text.cyan"
        mk.append("▲" if col == cur else ch, style=st)
    if _LEFT + plot_w + 13 <= width:
        mk.append("  ─", style="history.pace")
        mk.append(" even pace", style="text.muted")
    lines.append(mk)

    if not show_side:
        under = _text("Latest" if live else cur_t.strftime("%a %-d %H:%M"), _bold("text.ink"))
        for txt, st in side[1:]:
            if txt and "is on pace" not in txt and "unused" not in txt and txt != "No refills":
                part = txt.split(" refill")[0] if txt.startswith("↻ ") else txt
                under.append("  ")
                under.append(part, style=st or None)
        under.truncate(max(0, width))
        lines.append(under)
    if spare >= 2:
        lines.append(Text(""))
    z_lab = f"zoom: {zoom}"
    if width >= 72:
        nav = [("↑↓", "window"), ("←→", "time"), ("z", z_lab)]
        if not live:
            nav.append(("n", "latest"))
        fkeys = [*nav, ("r", "refresh"), ("t", "Now"), ("q", "quit")]
    elif width >= 56:
        fkeys = [("↑↓", "window"), ("←→", "time"), ("z", z_lab), ("t", "Now"), ("q", "quit")]
    elif width >= 42:
        fkeys = [("↑↓", "row"), ("←→", "time"), ("z", short), ("t", "Now"), ("q", "quit")]
    else:
        fkeys = [("↑↓←→", "nav"), ("z", short), ("t", "Now"), ("q", "quit")]
    footer = build_footer(fkeys, width=width)
    return Group(*lines[: max(0, height - 1)], footer)
