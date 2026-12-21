"""Terminal rendering for the usage dashboard."""

from __future__ import annotations

import json
import math
import re
from dataclasses import dataclass
from datetime import datetime, timezone

from rich.console import Console, ConsoleOptions, Group, RenderableType, RenderResult
from rich.spinner import Spinner
from rich.text import Text
from rich.theme import Theme

from .providers import ProviderSnapshot
from .snapshot import (
    normalized_warning_windows,
    pace_delta,
    percent_is_depleted,
    percent_is_valid,
    project_data,
    reconcile,
    signal_level,
    warning_window_ids,
)
from .snapshot import parse_reset_target as _parse_reset_target
from .tui_chrome import build_header

THEME = Theme(
    {
        "bg": "on color(17)",
        "panel": "on color(236)",
        "panel_alt": "on color(234)",
        "text.ink": "color(254)",
        "text.muted": "color(250)",
        "text.blue": "color(111)",
        "text.cyan": "color(117)",
        "text.teal": "color(80)",
        "text.green": "color(114)",
        "text.yellow": "color(221)",
        "text.orange": "color(215)",
        "text.red": "color(203)",
        "text.pink": "color(219)",
        "border": "color(67)",
        "shadow": "color(239)",
        "bar.empty": "color(244)",
        "bar.green": "color(114)",
        "bar.yellow": "color(221)",
        "bar.orange": "color(215)",
        "bar.red": "color(203)",
        # The expected-pace marker. Blue, David's call, and its own key rather
        # than a borrowed `bar.red` so the tier colours are not entangled with
        # it. Blue also happens to be the one hue no fill tier uses, which is
        # what the marker needs: it says "here is where you should be", not
        # "this provider is in trouble", and while it was red it was the same
        # colour as the fill on a red bar -- a 1.00 contrast ratio, i.e. gone,
        # on the one row where pace matters most.
        #
        # This exact blue because the marker crosses two very different
        # backgrounds: the light pastel fills, and the dark empty track. A
        # properly dark navy (#0000af) is crisp on the fill and then vanishes
        # into the terminal background out in the track, where the marker sits
        # whenever a provider is behind. #005fd7 is the darkest blue that stays
        # legible in both places -- 1.95-4.18 against the four fills, 2.42
        # against the terminal background.
        #
        # Used as a foreground on the bar's own fill glyph, never as a
        # background. Painting this as a background was tried twice and
        # rejected on sight both times: `▓` is a stipple, so a cell given a
        # background becomes the only solid one in a textured row.
        "bar.marker": "color(26)",
        "accent.codex": "color(111)",
        "accent.claude": "color(219)",
        "accent.gemini": "color(80)",
        "accent.copilot": "color(117)",
        "accent.vibe": "color(208)",
        "accent.opencode": "color(150)",
        "history.green": "color(65)",
        "history.orange": "color(173)",
        "history.red": "color(167)",
        "history.pace": "color(117)",
        "history.rule": "color(239)",
    }
)


@dataclass(frozen=True, slots=True)
class WindowRenderSpec:
    window_id: str
    session_label: str
    reset_label: str
    pace_label: str | None
    percent_key: str
    reset_key: str
    window_hours: float | None
    # When True, the row is hidden entirely if the provider reports no data for
    # it (percent is None) — as opposed to rendering "n/a". Used for the Codex 5h
    # window, which OpenAI removed in 2026-07 but may restore; the row reappears
    # automatically once the API reports the window again.
    omit_when_empty: bool = False
    # When True, the row is shown in the dashboard but has no router window in
    # snapshot.WINDOW_SPECS. Used for model-scoped allowances (Claude Fable):
    # the router vetoes on an entry's minimum window, so an exhausted
    # single-model allowance must not block the whole provider.
    display_only: bool = False


@dataclass(frozen=True, slots=True)
class ProviderRenderSpec:
    title: str
    subtitle: str
    windows: tuple[WindowRenderSpec, ...]


PROVIDER_RENDER_SPECS = {
    "Codex": ProviderRenderSpec(
        title="Codex",
        subtitle="Codex usage",
        windows=(
            WindowRenderSpec(
                "five_hour",
                "5h",
                "5h ↻",
                None,
                "five_hour_percent_left",
                "five_hour_reset",
                5.0,
                omit_when_empty=True,
            ),
            WindowRenderSpec(
                "weekly",
                "1w",
                "1w ↻",
                None,
                "weekly_percent_left",
                "weekly_reset",
                24.0 * 7.0,
            ),
        ),
    ),
    "Claude": ProviderRenderSpec(
        title="Claude",
        subtitle="Claude usage",
        windows=(
            WindowRenderSpec(
                "five_hour",
                "5h",
                "5h ↻",
                None,
                "session_percent_left",
                "primary_reset",
                5.0,
                omit_when_empty=True,
            ),
            WindowRenderSpec(
                "weekly",
                "1w",
                "1w ↻",
                None,
                "weekly_percent_left",
                "secondary_reset",
                24.0 * 7.0,
            ),
            WindowRenderSpec(
                "fable_weekly",
                "Fab",
                "Fab ↻",
                None,
                "fable_percent_left",
                "fable_reset",
                24.0 * 7.0,
                omit_when_empty=True,
                display_only=True,
            ),
        ),
    ),
    "Antigravity": ProviderRenderSpec(
        title="Antigravity",
        subtitle="Antigravity usage",
        windows=(
            WindowRenderSpec(
                "five_hour",
                "5h",
                "5h ↻",
                None,
                "five_hour_percent_left",
                "five_hour_reset",
                5.0,
            ),
            WindowRenderSpec(
                "weekly",
                "1w",
                "1w ↻",
                None,
                "weekly_percent_left",
                "weekly_reset",
                24.0 * 7.0,
            ),
        ),
    ),
    "Copilot": ProviderRenderSpec(
        title="Copilot",
        subtitle="Copilot usage",
        windows=(
            WindowRenderSpec(
                "premium",
                "mo",
                "mo ↻",
                None,
                "premium_percent_left",
                "premium_reset",
                None,
            ),
        ),
    ),
    # Windows are omitted (not "n/a") whenever the console response lacks them:
    # the provider raises when all three are missing, so a rendered card always
    # has at least one row and an absent window means the console changed.
    "OpenCode Go": ProviderRenderSpec(
        title="OpenCode Go",
        subtitle="OpenCode Go usage",
        windows=(
            WindowRenderSpec(
                "five_hour",
                "5h",
                "5h ↻",
                None,
                "five_hour_percent_left",
                "five_hour_reset",
                5.0,
                omit_when_empty=True,
            ),
            WindowRenderSpec(
                "weekly",
                "1w",
                "1w ↻",
                None,
                "weekly_percent_left",
                "weekly_reset",
                24.0 * 7.0,
                omit_when_empty=True,
            ),
            WindowRenderSpec(
                "monthly",
                "mo",
                "mo ↻",
                None,
                "monthly_percent_left",
                "monthly_reset",
                # Subscription-anchored month (28-31 days); 30-day approximation.
                24.0 * 30.0,
                omit_when_empty=True,
            ),
        ),
    ),
}


ANTIGRAVITY_CG_WINDOWS = (
    WindowRenderSpec(
        "cg_five_hour",
        "cg5",
        "cg5 ↻",
        None,
        "third_party_five_hour_percent_left",
        "third_party_five_hour_reset",
        5.0,
        omit_when_empty=True,
    ),
    WindowRenderSpec(
        "cg_weekly",
        "cg1w",
        "cg1w ↻",
        None,
        "third_party_weekly_percent_left",
        "third_party_weekly_reset",
        24.0 * 7.0,
        omit_when_empty=True,
    ),
)


# ---------------------------------------------------------------------------
# Shared helpers (business logic, kept from original)
# ---------------------------------------------------------------------------


def _plain(value: object | None) -> str:
    if value is None or value == "":
        return "n/a"
    return str(value)


def _truncate(text: str, width: int) -> str:
    if len(text) <= width:
        return text
    if width <= 1:
        return text[:width]
    return text[: width - 1] + "…"


def _format_clock(hour: int, minute: int) -> str:
    return f"{hour:02d}:{minute:02d}"


def _cached_badge_text(snapshot: ProviderSnapshot, now: datetime) -> str:
    if not snapshot.cached_since:
        return "live"
    age_seconds = max(0, int((now - snapshot.cached_since).total_seconds()))
    if age_seconds < 60:
        return "cached <1m"
    age_minutes = age_seconds // 60
    if age_minutes < 60:
        return f"cached {age_minutes}m"
    age_hours = age_minutes // 60
    return f"cached {age_hours}h"


def _format_reset_display(reset_text: str | None, now: datetime) -> str:
    if not reset_text or reset_text == "n/a":
        return "n/a"
    target = _parse_reset_target(reset_text, now)
    if target is None:
        value = reset_text.replace("Resets", "").replace("resets", "").strip()
        return re.sub(r"\s+", " ", value)

    if target.date() != now.date():
        return target.strftime("%b %d ") + _format_clock(target.hour, target.minute)

    return _format_clock(target.hour, target.minute)


def _pace_value(
    percent_left: float | None,
    reset_text: str | None,
    now: datetime,
    window_hours: float | None,
) -> float | None:
    """Return a session window's numeric pace delta, or None if incomputable.

    Split out of :func:`_pace_label` so the row's *color* and its *label* are
    driven by the same number instead of recomputing it two ways.
    """
    if percent_left is None or window_hours is None:
        return None
    target = _parse_reset_target(reset_text, now)
    if target is None:
        return None
    return pace_delta(percent_left, target, window_hours * 3600.0, now)


def _format_pace_delta(delta: float | None) -> str:
    """Format a pace delta as "N% ahead" / "N% behind" / "on pace" / "n/a".

    Shared by `_pace_label` and `_billing_cycle_pace_label`, whose only
    difference is the units their raw delta arrives in. The wording itself
    is held in step with `GradusKit`'s `paceLabel(paceDelta:)` (Mac and iOS)
    by `Tests/GradusKitTests/Fixtures/pace-labels.json`, which both language's
    test suites read — see that file's header.

    Rounds half away from zero rather than the `round()` builtin's
    round-half-to-even, so a boundary value renders the same digit as the
    Swift implementation.
    """
    if delta is None:
        return "n/a"
    diff_points = int(abs(delta) * 100 + 0.5)
    if abs(delta) <= 0.05:
        return "on pace"
    return f"{diff_points}% {'ahead' if delta > 0 else 'behind'}"


def _pace_label(
    percent_left: float | None,
    reset_text: str | None,
    now: datetime,
    window_hours: float | None,
) -> str:
    return _format_pace_delta(_pace_value(percent_left, reset_text, now, window_hours))


def _expected_remaining(percent_left: float | None, delta: float | None) -> float | None:
    """Return the expected remaining percentage for a valid pace calculation."""
    if not percent_is_valid(percent_left) or delta is None or not math.isfinite(delta):
        return None
    return max(0.0, min(100.0, float(percent_left) - (delta * 100.0)))


def _expected_session_remaining(
    percent_left: float | None,
    reset_text: str | None,
    now: datetime,
    window_hours: float | None,
) -> float | None:
    """Return a session window's expected remaining percentage, if computable."""
    try:
        if window_hours is None or not math.isfinite(window_hours) or window_hours <= 0:
            return None
        target = _parse_reset_target(reset_text, now)
        return _expected_remaining(
            percent_left,
            pace_delta(percent_left, target, window_hours * 3600.0, now),
        )
    except (OverflowError, TypeError, ValueError):
        # Malformed provider reset metadata must not take down dashboard
        # rendering; the row simply omits its expected-pace marker.
        return None


def _expected_billing_remaining(
    percent_left: float | None,
    start_iso: str | None,
    end_iso: str | None,
    now: datetime,
) -> float | None:
    """Return a billing window's expected remaining percentage, if computable."""
    if (
        not isinstance(start_iso, str)
        or not isinstance(end_iso, str)
        or not start_iso
        or not end_iso
    ):
        return None
    try:
        start = datetime.fromisoformat(start_iso)
        end = datetime.fromisoformat(end_iso)
    except ValueError:
        return None
    try:
        start, end = reconcile(start, end)
        total_seconds = max(1.0, (end - start).total_seconds())
        return _expected_remaining(percent_left, pace_delta(percent_left, end, total_seconds, now))
    except (OverflowError, TypeError, ValueError):
        # Mixed or malformed datetime metadata must not take down dashboard
        # rendering; the row simply omits its expected-pace marker.
        return None


# Largest percentage still drawn with a decimal place. Not cosmetic:
# `percent_is_depleted` treats <= 0.5 as exhausted, so a window at 0.6 is live
# -- and truncating it to a whole number gives "0", which reads as exhausted.
# A decimal below 10 is what keeps a live window from displaying as an empty
# one. Mirrored by `GradusKit.percentDecimalCeiling`.
_PERCENT_DECIMAL_CEILING = 10.0

# Absorbs the float error in `100.0 - used`, which lands a true 9.1 at
# 9.099999999999994 and would floor it to 9.0. Measured over the realistic
# producer range: 40 affected values below 10, 123 overall.
_TRUNCATION_EPSILON = 1e-9

_PERCENT_MISSING_TEXT = "n/a"


def _truncated(value: float, places: int) -> float:
    """Truncate toward zero at ``places`` decimals, float error absorbed."""
    scale = 10.0**places
    return math.floor(value * scale + _TRUNCATION_EPSILON) / scale


def _percent_str(percent: float) -> str:
    """The displayed number for a remaining percentage, without a ``%``.

    Truncates rather than rounds: this is remaining budget, so rounding up
    would claim more headroom than exists (47.8 -> "47", never "48").

    Mirrored by `GradusKit.percentText`; the shared truth table at
    `app/GradusKit/Tests/GradusKitTests/Fixtures/percent-format.json` is read
    by both suites, so a one-sided change fails on both.
    """
    if not math.isfinite(percent):
        return _PERCENT_MISSING_TEXT
    if percent < _PERCENT_DECIMAL_CEILING:
        return f"{_truncated(percent, 1):.1f}"
    return f"{int(_truncated(percent, 0))}"


def _format_percent_value(percent: float | None) -> str:
    """A whole percentage label, ``%`` included, with no reading handled once.

    Mirrored by `GradusKit.percentDisplay`.
    """
    if percent is None or not math.isfinite(percent):
        return _PERCENT_MISSING_TEXT
    return f"{_percent_str(percent)}%"


def _is_empty_window(percent: float | None) -> bool:
    """Return True only for an exactly depleted remaining percentage."""
    return percent_is_depleted(percent)


def _provider_is_empty(snapshot: ProviderSnapshot, now: datetime) -> bool:
    """Return True when the provider should switch to the depleted/empty view."""
    if not snapshot.ok or not snapshot.data:
        return False
    name = snapshot.name.removesuffix(" [HTTP]")
    if name == "Antigravity":
        # Gemini and C+G quotas are independently usable. Keep the normal
        # panel whenever either group has capacity, even when the other is
        # depleted. This is intentionally based on the raw numeric values so
        # the UI does not depend on router/snapshot window publication.
        percent_keys = tuple(
            window.percent_key
            for window in (*PROVIDER_RENDER_SPECS[name].windows, *ANTIGRAVITY_CG_WINDOWS)
        )
        values = [snapshot.data.get(key) for key in percent_keys]
        available = [value for value in values if percent_is_valid(value)]
        if available and all(percent_is_depleted(value) for value in available):
            return True
        # Each pool (native Gemini, third-party C+G) is itself blocked the
        # moment either of its two windows hits 0% -- same "any window at
        # 0% blocks usage" rule Codex/Claude already use. The provider as a
        # whole is only exhausted once BOTH pools are blocked, including via
        # different windows (e.g. native 5h=0% and third-party 1w=0%, even
        # though native 1w and third-party 5h both still have capacity).
        native_blocked = percent_is_depleted(
            snapshot.data.get("five_hour_percent_left")
        ) or percent_is_depleted(snapshot.data.get("weekly_percent_left"))
        third_party_blocked = percent_is_depleted(
            snapshot.data.get("third_party_five_hour_percent_left")
        ) or percent_is_depleted(snapshot.data.get("third_party_weekly_percent_left"))
        return native_blocked and third_party_blocked

    if name == "Codex":
        # Codex's 5h and 1w windows are tranches of one quota: either window
        # at 0% empties the whole provider.
        return percent_is_depleted(
            snapshot.data.get("five_hour_percent_left")
        ) or percent_is_depleted(snapshot.data.get("weekly_percent_left"))

    windows = normalized_warning_windows(snapshot, now)
    depleted = {
        str(window["id"]) for window in windows if percent_is_depleted(window["percent_left"])
    }
    available = {str(window["id"]) for window in windows}
    if name == MISTRAL_NAME:
        return bool(available) and depleted == available
    return bool(depleted)


def _copilot_monthly_reset_target(now: datetime) -> datetime:
    utc_now = now.astimezone(timezone.utc)
    year = utc_now.year + (1 if utc_now.month == 12 else 0)
    month = 1 if utc_now.month == 12 else utc_now.month + 1
    return datetime(year, month, 1, 0, 0, tzinfo=timezone.utc)


def _billing_cycle_pace_value(
    percent_left: float | None,
    start_iso: str | None,
    end_iso: str | None,
    now: datetime,
) -> float | None:
    """Return a billing cycle's numeric pace delta, or None if incomputable.

    Billing cycles carry explicit start/end dates rather than a rolling window
    length, so they need their own total-seconds derivation; the resulting
    delta feeds the same ramp as a session window's.
    """
    if percent_left is None or not start_iso or not end_iso:
        return None
    try:
        start = datetime.fromisoformat(start_iso)
        end = datetime.fromisoformat(end_iso)
    except ValueError:
        return None
    start, end = reconcile(start, end)
    total_seconds = max(1.0, (end - start).total_seconds())
    return pace_delta(percent_left, end, total_seconds, now)


def _billing_cycle_pace_label(
    percent_left: float | None,
    start_iso: str | None,
    end_iso: str | None,
    now: datetime,
) -> str:
    """Compute pace label for any billing cycle with known start and end dates."""
    return _format_pace_delta(_billing_cycle_pace_value(percent_left, start_iso, end_iso, now))


def _provider_display_fields(snapshot: ProviderSnapshot, now: datetime) -> dict[str, str]:
    if not snapshot.data:
        return {}
    spec = PROVIDER_RENDER_SPECS.get(snapshot.name)
    if spec is None:
        return {}
    display: dict[str, str] = {}
    for window in spec.windows:
        raw_reset = snapshot.data.get(window.reset_key)
        display[f"{window.window_id}_reset_display"] = _format_reset_display(
            None if raw_reset is None else str(raw_reset),
            now,
        )
    return display


# ---------------------------------------------------------------------------
# Rich style helpers
# ---------------------------------------------------------------------------


#: The ramp itself lives in ``snapshot.py`` next to ``window_warns``, which is
#: defined in terms of it. Only the style mapping is presentation and belongs
#: here.
_SIGNAL_STYLES: dict[str, str] = {
    "green": "bar.green",
    "yellow": "bar.yellow",
    "orange": "bar.orange",
    "red": "bar.red",
    "unknown": "text.muted",
}


def _style_for_signal(percent: float | None, pace: float | None) -> str:
    """Return the Rich theme style for a window's pace-aware signal level."""
    return _SIGNAL_STYLES[signal_level(percent, pace)]


# Mistral's two allowances are separate snapshot entries (Switchyard routes on
# each by name) but one card in the TUI: "Vibe" is the API allowance and
# "Vibe Code" the Vibe Code allowance. ``merge_mistral_snapshots`` folds them
# into a synthetic MISTRAL_NAME snapshot whose data keys carry these prefixes.
MISTRAL_NAME = "Mistral"
MISTRAL_BARS: tuple[tuple[str, str, str], ...] = (
    ("Vibe", "api_", "API"),
    ("Vibe Code", "vibe_", "Vibe"),
)
MISTRAL_DATA_KEYS = ("usage_percent", "reset_at", "start_date", "end_date")
# Standalone entry names (a direct panel render of one allowance, no merge).
MISTRAL_ENTRY_NAMES = frozenset({"Vibe", "Vibe Code"})

ACCENT_STYLES: dict[str, str] = {
    "Codex": "accent.codex",
    "Antigravity": "accent.gemini",
    "Claude": "accent.claude",
    "Gemini": "accent.gemini",
    "Copilot": "accent.copilot",
    "Vibe": "accent.vibe",
    "Vibe Code": "accent.vibe",
    "Mistral": "accent.vibe",
    "OpenCode Go": "accent.opencode",
}


# ---------------------------------------------------------------------------
# Rich renderables
# ---------------------------------------------------------------------------


# The glyph the bar's fill is drawn with. The marker uses it too, which is the
# whole point of the marker's design -- see `_marker_index`.
_FILL_GLYPH = "▓"


class PercentageBar:
    """Custom Rich renderable: a static percentage bar using block characters."""

    def __init__(
        self, percent: float | None, style: str, expected_remaining: float | None = None
    ) -> None:
        self.percent = percent
        self.style = style
        self.expected_remaining = expected_remaining

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        width = options.max_width
        if self.percent is None:
            yield Text("·" * width, style="shadow")
            return
        # `filled` is a *count* of cells, so rounding it is right -- it picks the
        # nearest drawable length. The marker below is an *index*, which is why
        # it does not get the same treatment.
        filled = max(0, min(width, round(width * self.percent / 100)))
        marker_index = self._marker_index(width)
        bar = Text()
        for index in range(width):
            if index == marker_index:
                bar.append(_FILL_GLYPH, style="bar.marker")
            elif index < filled:
                bar.append(_FILL_GLYPH if index < filled - 1 else "█", style=self.style)
            else:
                bar.append("░", style="bar.empty")
        yield bar

    def _marker_index(self, width: int) -> int | None:
        """Which cell the expected-pace marker claims, if there is one.

        The marker is one whole cell of `_FILL_GLYPH` in the marker colour --
        the bar's own fill glyph, recoloured. That is a deliberate choice over
        a thin stroke, and the reasoning is worth keeping because three
        attempts went the other way first.

        A thin stroke can be positioned inside a cell, which triples the
        marker's resolution, but it costs two things that turned out to matter
        more. Sub-cell placement needs a different glyph per position (`▏ ┃ ▕`)
        and those ink 2, 4 and 1 pixels respectively, so the marker visibly
        changes thickness as it slides -- David: "some of these blue bars are
        thinner than others too." And a thin stroke inks at most 36% of its
        cell against the fill's 67%, so the rest of the cell shows the terminal
        background: "black bar is STILL there". Painting that remainder makes
        the cell the only *solid* one in a stippled row, which reads worse
        again. All three complaints are the same geometry, and there is no
        arrangement of glyphs that escapes it -- fine movement, constant width
        and no dark cell cannot coexist in a character grid.

        Drawing the marker with the fill glyph settles all of it: identical ink
        coverage to its neighbours so nothing shows through, identical width
        every time, and the same texture as the bar it sits in. The cost, which
        David chose knowingly, is that the marker steps one whole cell at a
        time -- about 7 points on the 14-cell bars here.
        """
        if self.expected_remaining is None or width <= 0:
            return None
        position = min(1.0, max(0.0, self.expected_remaining / 100)) * width
        # `int`, not `round`. The value names a *boundary* between two cells and
        # the marker then claims the cell to the right of it, so rounding up put
        # the mark a full cell past the boundary it was meant to name.
        return min(width - 1, int(position))


class RowCollector:
    """Collect rendered row cells for the aligned Now list.

    Mirrors the small subset of ``rich.table.Table`` the row builders need
    (``add_row``) so the same helpers feed every provider layout without
    depending on Rich's table geometry.
    """

    def __init__(self) -> None:
        self.rows: list[
            tuple[RenderableType, RenderableType, RenderableType, RenderableType, RenderableType]
        ] = []

    def add_row(
        self,
        label: RenderableType,
        percent: RenderableType,
        bar: RenderableType,
        reset: RenderableType,
        pace: RenderableType,
    ) -> None:
        """Store one row's five cells in column order."""
        self.rows.append((label, percent, bar, reset, pace))


# ---------------------------------------------------------------------------
# Panel builders
# ---------------------------------------------------------------------------


def _pace_style(pace: str) -> str:
    if pace.endswith(" ahead"):
        return "text.green"
    if pace.endswith(" behind"):
        return "text.red"
    if pace == "on pace":
        return "text.yellow"
    return "text.muted"


def _add_usage_rows(
    collector: RowCollector,
    data: dict[str, object],
    now: datetime,
    windows: tuple[WindowRenderSpec, ...],
) -> None:
    """Add one row per window: label | % | bar | reset | pace."""
    for window in windows:
        percent = data.get(window.percent_key)
        if window.omit_when_empty and percent is None:
            continue
        reset = data.get(window.reset_key)
        reset_str = None if reset is None else str(reset)
        pace_value = _pace_value(percent, reset_str, now, window.window_hours)
        style = _style_for_signal(percent, pace_value)
        reset_display = _format_reset_display(reset_str, now)
        pace = _pace_label(percent, reset_str, now, window.window_hours)
        collector.add_row(
            Text(window.session_label, style="text.muted"),
            Text(_format_percent_value(percent), style=style),
            PercentageBar(
                percent,
                style,
                _expected_session_remaining(percent, reset_str, now, window.window_hours),
            ),
            Text(reset_display, style="text.cyan"),
            Text(pace, style=_pace_style(pace)),
        )


def _codex_credits_text(value: object) -> str | None:
    """Format validated Codex credits as an integer or decimal string."""
    if (
        isinstance(value, bool)
        or not isinstance(value, (int, float))
        or not math.isfinite(value)
        or value < 0
    ):
        return None
    val = float(value)
    if val.is_integer():
        return f"{int(val):,}"
    formatted = f"{val:,.2f}"
    trimmed = formatted.rstrip("0")
    return f"{trimmed}0" if trimmed.endswith(".") else trimmed


def _dollar_credit_text(value: object) -> str | None:
    """Format a validated dollar balance with two decimals."""
    if (
        isinstance(value, bool)
        or not isinstance(value, (int, float))
        or not math.isfinite(value)
        or value < 0
    ):
        return None
    return f"${float(value):.2f}"


def _zen_credit_text(value: object) -> str | None:
    """Format a validated OpenCode Zen balance as USD with three decimals."""
    if (
        isinstance(value, bool)
        or not isinstance(value, (int, float))
        or not math.isfinite(value)
        or value < 0
    ):
        return None
    return f"${float(value):.3f}"


def _provider_credit_entry(name: str, data: dict[str, object] | None) -> tuple[str, str] | None:
    """Extract (label, formatted_value) for a provider's optional credits."""
    if not data:
        return None
    clean_name = name.removesuffix(" [HTTP]")
    lower_name = clean_name.lower()
    if "opencode" in lower_name:
        credit = _zen_credit_text(data.get("zen_credit"))
        return ("Zen credit", credit) if credit else None
    if "codex" in lower_name:
        credits = _codex_credits_text(data.get("credits"))
        return ("Credits", credits) if credits else None
    if "claude" in lower_name:
        balance = _dollar_credit_text(data.get("credit_balance"))
        return ("Credit", balance) if balance else None
    return None


def _antigravity_cg_data(data: dict[str, object]) -> dict[str, object]:
    """Return the C+G windows that have a valid, reportable percentage.

    Malformed or missing values are excluded so a downstream row is never
    rendered from invalid data. A valid value renders regardless of level,
    including a fully unused 100% pool — every tracked window stays visible.
    """
    visible: dict[str, object] = {}
    for window in ANTIGRAVITY_CG_WINDOWS:
        percent = data.get(window.percent_key)
        if percent_is_valid(percent):
            visible[window.percent_key] = percent
            reset = data.get(window.reset_key)
            if reset is not None:
                visible[window.reset_key] = reset
    return visible


def _add_antigravity_rows(
    collector: RowCollector,
    data: dict[str, object],
    now: datetime,
    gemini_windows: tuple[WindowRenderSpec, ...],
) -> None:
    """Add baseline Gemini rows followed by active C+G quota rows."""
    _add_usage_rows(collector, data, now, gemini_windows)
    _add_usage_rows(collector, _antigravity_cg_data(data), now, ANTIGRAVITY_CG_WINDOWS)


def _add_empty_view(collector: RowCollector, snapshot: ProviderSnapshot, now: datetime) -> None:
    """Add exhausted-provider rows in the normal list columns.

    Depleted windows show their own reset. Non-depleted windows (still blocked
    because another window in the same quota pool is at 0%) show that pool's
    blocking reset and a ``blocked`` pace label. Antigravity has two
    independent pools (native Gemini, third-party C+G) that can each be blocked
    via a different window, so the blocking reset is computed per pool rather
    than once globally.
    """
    data = snapshot.data
    assert data is not None
    name = snapshot.name.removesuffix(" [HTTP]")

    def _row(label: str, reset_str: str | None, pace_label: str, *, is_na: bool = False) -> None:
        if is_na:
            collector.add_row(
                Text(label, style="text.muted"),
                Text("n/a", style="text.muted"),
                PercentageBar(0.0, "bar.red"),
                Text(""),
                Text(""),
            )
            return
        collector.add_row(
            Text(label, style="text.muted"),
            Text(f"{_percent_str(0.0)}%", style="bar.red"),
            PercentageBar(0.0, "bar.red"),
            Text(_format_reset_display(reset_str, now), style="text.red"),
            Text(pace_label, style="text.red"),
        )

    def _pool_blocking_reset(pool_windows: tuple[WindowRenderSpec, ...]) -> str | None:
        """Reset of the first depleted window in this pool -- what blocks it."""
        for window in pool_windows:
            if _is_empty_window(data.get(window.percent_key)):
                raw = data.get(window.reset_key)
                return None if raw is None else str(raw)
        return None

    spec = PROVIDER_RENDER_SPECS.get(name)
    if spec:
        if name == "Antigravity":
            pools: tuple[tuple[WindowRenderSpec, ...], ...] = (spec.windows, ANTIGRAVITY_CG_WINDOWS)
        else:
            pools = (spec.windows,)
        windows = tuple(window for pool in pools for window in pool)
        blocking_reset_by_key: dict[str, str | None] = {}
        for pool in pools:
            pool_blocking = _pool_blocking_reset(pool)
            for window in pool:
                blocking_reset_by_key[window.percent_key] = pool_blocking

        for window in windows:
            percent = data.get(window.percent_key)
            if window.omit_when_empty and percent is None:
                continue
            if name == "Antigravity" and not percent_is_valid(percent):
                continue
            if percent is None:
                _row(window.session_label, None, "", is_na=True)
            elif _is_empty_window(percent):
                raw = data.get(window.reset_key)
                _row(window.session_label, None if raw is None else str(raw), "empty")
            else:
                # Window has remaining capacity but its pool is blocked;
                # show that pool's blocking reset so the user knows when
                # they can work again.
                _row(window.session_label, blocking_reset_by_key[window.percent_key], "blocked")
    elif name in MISTRAL_ENTRY_NAMES:
        reset_value = data.get("reset_at")
        _row("mo", str(reset_value) if isinstance(reset_value, str) else None, "empty")
    elif name == MISTRAL_NAME:
        for _, prefix, label in MISTRAL_BARS:
            if not isinstance(data.get(f"{prefix}usage_percent"), (int, float)):
                continue
            reset_value = data.get(f"{prefix}reset_at")
            _row(label, str(reset_value) if isinstance(reset_value, str) else None, "empty")


def _add_copilot_rows(collector: RowCollector, data: dict[str, object], now: datetime) -> None:
    """Add Copilot-specific monthly metric rows."""
    remaining = data.get("premium_percent_left")
    percent_left = float(remaining) if isinstance(remaining, (int, float)) else None
    reset_value = (
        data.get("premium_reset")
        or f"Resets {_copilot_monthly_reset_target(now).astimezone().strftime('%b %d at %H:%M')}"
    )
    utc_now = now.astimezone(timezone.utc)
    start = utc_now.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
    end = _copilot_monthly_reset_target(utc_now)
    pace_text = _billing_cycle_pace_label(percent_left, start.isoformat(), end.isoformat(), utc_now)

    style = _style_for_signal(
        percent_left,
        _billing_cycle_pace_value(percent_left, start.isoformat(), end.isoformat(), utc_now),
    )
    value_text = _format_percent_value(percent_left)
    reset_display = _format_reset_display(None if reset_value is None else str(reset_value), now)
    collector.add_row(
        Text("mo", style="text.muted"),
        Text(value_text, style=style),
        PercentageBar(
            percent_left,
            style,
            _expected_billing_remaining(percent_left, start.isoformat(), end.isoformat(), utc_now),
        ),
        Text(reset_display, style="text.cyan"),
        Text(pace_text, style=_pace_style(pace_text)),
    )


def _add_vibe_rows(collector: RowCollector, data: dict[str, object], now: datetime) -> None:
    """Add Mistral Vibe monthly usage rows."""
    _add_mistral_bar(collector, "mo", data, "", now)


def _add_mistral_rows(collector: RowCollector, data: dict[str, object], now: datetime) -> None:
    """Add one monthly bar per Mistral allowance present in the merged card."""
    for _, prefix, label in MISTRAL_BARS:
        if isinstance(data.get(f"{prefix}usage_percent"), (int, float)):
            _add_mistral_bar(collector, label, data, prefix, now)


def _add_mistral_bar(
    collector: RowCollector, label: str, data: dict[str, object], prefix: str, now: datetime
) -> None:
    """Add one calendar-month allowance bar (percent used is inverted to percent left)."""
    usage_percent = data.get(f"{prefix}usage_percent")
    if isinstance(usage_percent, (int, float)):
        percent_left = max(0.0, 100.0 - float(usage_percent))
    else:
        percent_left = None

    reset_value = data.get(f"{prefix}reset_at")
    value_text = _format_percent_value(percent_left)
    reset_display = _format_reset_display(None if reset_value is None else str(reset_value), now)
    start_iso = data.get(f"{prefix}start_date")
    end_iso = data.get(f"{prefix}end_date")
    cycle_start = str(start_iso) if isinstance(start_iso, str) else None
    cycle_end = str(end_iso) if isinstance(end_iso, str) else None
    style = _style_for_signal(
        percent_left, _billing_cycle_pace_value(percent_left, cycle_start, cycle_end, now)
    )
    pace_text = _billing_cycle_pace_label(percent_left, cycle_start, cycle_end, now)
    collector.add_row(
        Text(label, style="text.muted"),
        Text(value_text, style=style),
        PercentageBar(
            percent_left,
            style,
            _expected_billing_remaining(percent_left, cycle_start, cycle_end, now),
        ),
        Text(reset_display, style="text.cyan"),
        Text(pace_text, style=_pace_style(pace_text)),
    )


def _add_generic_rows(collector: RowCollector, data: dict[str, object], source: str) -> None:
    """Add generic key-value rows for unknown providers."""
    _e = Text("")
    collector.add_row(Text("status", style="text.muted"), Text("ok", style="text.ink"), _e, _e, _e)
    collector.add_row(
        Text("source", style="text.muted"), Text(source, style="text.ink"), _e, _e, _e
    )
    count = 0
    for key, value in sorted(data.items()):
        if key == "raw_text":
            continue
        label = key.replace("_", " ")[:12]
        collector.add_row(
            Text(label, style="text.muted"),
            Text(_plain(value), style="text.ink"),
            _e,
            _e,
            _e,
        )
        count += 1
        if count >= 4:
            break


# ---------------------------------------------------------------------------
# Dashboard composition
# ---------------------------------------------------------------------------


def merge_mistral_snapshots(snapshots: list[ProviderSnapshot]) -> list[ProviderSnapshot]:
    """Fold the "Vibe" (API) and "Vibe Code" entries into one MISTRAL_NAME card.

    The published snapshot keeps them separate; only the TUI shows one card. The
    merged card sits where the first of the two was, is ok when either is, and
    carries only the allowances that probed successfully.
    """
    members = {snap.name: snap for snap in snapshots if snap.name in MISTRAL_ENTRY_NAMES}
    if not members:
        return snapshots
    ok_members = {name: snap for name, snap in members.items() if snap.ok and snap.data}
    first = next(snap for snap in snapshots if snap.name in MISTRAL_ENTRY_NAMES)
    if ok_members:
        data: dict[str, object] = {}
        for entry_name, prefix, _ in MISTRAL_BARS:
            member = ok_members.get(entry_name)
            if member is not None and member.data is not None:
                for key in MISTRAL_DATA_KEYS:
                    if key in member.data:
                        data[f"{prefix}{key}"] = member.data[key]
        cached = [m.cached_since for m in ok_members.values() if m.cached_since]
        merged = ProviderSnapshot(
            name=MISTRAL_NAME,
            ok=True,
            source=next(iter(ok_members.values())).source,
            data=data,
            cached_since=min(cached) if len(cached) == len(ok_members) else None,
        )
    else:
        merged = ProviderSnapshot(
            name=MISTRAL_NAME, ok=False, source=first.source, error=first.error
        )
    out: list[ProviderSnapshot] = []
    placed = False
    for snap in snapshots:
        if snap.name in MISTRAL_ENTRY_NAMES:
            if not placed:
                out.append(merged)
                placed = True
            continue
        out.append(snap)
    return out


TUI_SORT_LABELS = {
    "urgent": "Most urgent",
    "reset": "Reset soonest",
    "name": "Name A-Z",
}


def _sort_provider_partition(
    snapshots: list[ProviderSnapshot], now: datetime, sort_option: str
) -> list[ProviderSnapshot]:
    """Sort one active/exhausted partition using the app-equivalent modes."""

    def percent_values(snapshot: ProviderSnapshot) -> list[float]:
        if not snapshot.data:
            return []
        return [
            float(value)
            for key, value in snapshot.data.items()
            if key.endswith("percent_left") and percent_is_valid(value)
        ]

    def reset_target(snapshot: ProviderSnapshot) -> float:
        targets: list[float] = []
        for key, value in (snapshot.data or {}).items():
            if not key.endswith("reset") or not isinstance(value, str):
                continue
            target = _parse_reset_target(value, now)
            if target is not None:
                if target.tzinfo is None:
                    target = target.replace(tzinfo=now.tzinfo)
                targets.append(target.timestamp())
        return min(targets) if targets else math.inf

    if sort_option == "urgent":
        return sorted(
            snapshots,
            key=lambda snapshot: (
                0 if not snapshot.ok else 1 if warning_window_ids(snapshot, now) else 2,
                min(percent_values(snapshot), default=math.inf),
                snapshot.name,
            ),
        )
    if sort_option == "reset":
        return sorted(snapshots, key=lambda snapshot: (reset_target(snapshot), snapshot.name))
    if sort_option == "input":
        return list(snapshots)
    return sorted(snapshots, key=lambda snapshot: snapshot.name)


TUI_SORT_LABELS = {
    "urgent": "Most urgent",
    "reset": "Reset soonest",
    "name": "Name A-Z",
}


def _sort_provider_partition(
    snapshots: list[ProviderSnapshot], now: datetime, sort_option: str
) -> list[ProviderSnapshot]:
    """Sort one active/exhausted partition using the app-equivalent modes."""

    def percent_values(snapshot: ProviderSnapshot) -> list[float]:
        if not snapshot.data:
            return []
        return [
            float(value)
            for key, value in snapshot.data.items()
            if key.endswith("percent_left") and percent_is_valid(value)
        ]

    def reset_target(snapshot: ProviderSnapshot) -> float:
        targets: list[float] = []
        for key, value in (snapshot.data or {}).items():
            if not key.endswith("reset") or not isinstance(value, str):
                continue
            target = _parse_reset_target(value, now)
            if target is not None:
                if target.tzinfo is None:
                    target = target.replace(tzinfo=now.tzinfo)
                targets.append(target.timestamp())
        return min(targets) if targets else math.inf

    if sort_option == "urgent":
        return sorted(
            snapshots,
            key=lambda snapshot: (
                0 if not snapshot.ok else 1 if warning_window_ids(snapshot, now) else 2,
                min(percent_values(snapshot), default=math.inf),
                snapshot.name,
            ),
        )
    if sort_option == "reset":
        return sorted(snapshots, key=lambda snapshot: (reset_target(snapshot), snapshot.name))
    if sort_option == "input":
        return list(snapshots)
    return sorted(snapshots, key=lambda snapshot: snapshot.name)


def build_loading_screen(message: str, elapsed_seconds: float = 0.0, *, width: int = 80) -> Group:
    """Build the startup screen shown until the first snapshot is read."""
    return Group(
        build_header("Now", width, f"starting {elapsed_seconds:0.1f}s"),
        Text(""),
        Spinner("dots", text=Text(message, style="text.ink"), style="text.cyan"),
        Text("The first refresh can take a few seconds.", style="text.muted"),
    )


# ---------------------------------------------------------------------------
# JSON output (no Rich dependency — plain string)
# ---------------------------------------------------------------------------


def render_json(snapshots: list[ProviderSnapshot], updated_at: datetime) -> str:
    payload = {
        "updated_at": updated_at.isoformat(),
        "providers": [
            {
                "name": snap.name,
                "ok": snap.ok,
                "source": snap.source,
                "data": project_data(snap),
                "display": _provider_display_fields(snap, updated_at),
                "error": snap.error[:200] if snap.error else snap.error,
            }
            for snap in snapshots
        ],
    }
    return json.dumps(payload, indent=2, sort_keys=True)
