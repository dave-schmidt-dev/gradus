"""UI rendering tests — Rich-based rendering pipeline."""

from __future__ import annotations

import json
import math
import pathlib
import re
import unittest
from datetime import datetime, timezone
from io import StringIO

from rich.console import Console
from rich.text import Text

from gradus import ui as ui_module
from gradus.now_view import build_dashboard
from gradus.providers import ProviderSnapshot
from gradus.snapshot import (
    ANTIGRAVITY_AUTH_RETRY_MESSAGE,
    SAFE_DATA_KEYS,
    percent_is_depleted,
    signal_level,
    window_warns,
)
from gradus.ui import (
    _FILL_GLYPH,
    THEME,
    PercentageBar,
    _billing_cycle_pace_label,
    _codex_credits_text,
    _dollar_credit_text,
    _expected_remaining,
    _format_pace_delta,
    _format_percent_value,
    _format_reset_display,
    _pace_label,
    _percent_str,
    _provider_credit_entry,
    _provider_is_empty,
    _style_for_signal,
    _zen_credit_text,
    build_loading_screen,
    merge_mistral_snapshots,
    render_json,
)


def _capture(renderable, *, width: int = 80) -> str:
    """Render a Rich renderable to plain text via Console capture."""
    console = Console(
        file=StringIO(),
        theme=THEME,
        force_terminal=False,
        width=width,
        no_color=True,
        _environ={"TERM": "xterm-256color"},
    )
    console.print(renderable)
    return console.file.getvalue()


def _provider_view(snap: ProviderSnapshot, now: datetime, *, auth_fix_key: str | None = None):
    """Render one provider through the aligned Now list at the capture width."""
    fix_actions = {auth_fix_key: (snap.name, "cli", "fix")} if auth_fix_key else None
    return build_dashboard([snap], now, 30, fix_actions=fix_actions)


def _marker_cells(percent: float, expected_remaining: float | None, *, width: int) -> list[int]:
    """Cell indices carrying the marker style, found by style rather than glyph.

    The marker is drawn with the bar's own fill glyph, so nothing in the plain
    text distinguishes it — only its style does. Any test that looked for a
    distinct marker character would now match every filled cell in the bar.
    """
    console = Console(
        file=StringIO(),
        theme=THEME,
        force_terminal=True,
        width=width,
        _environ={"TERM": "xterm-256color"},
    )
    rendered = next(
        PercentageBar(percent, "bar.green", expected_remaining=expected_remaining).__rich_console__(
            console, console.options
        )
    )
    assert isinstance(rendered, Text)
    return [
        index
        for index in range(len(rendered.plain))
        for span in rendered.spans
        if span.style == "bar.marker" and span.start <= index < span.end
    ]


def _capture_colored(renderable, *, width: int = 80) -> str:
    """Render keeping ANSI colour, which is the only way to see the marker."""
    console = Console(
        file=StringIO(),
        theme=THEME,
        force_terminal=True,
        width=width,
        _environ={"TERM": "xterm-256color"},
    )
    console.print(renderable)
    return console.file.getvalue()


_MARKER_ANSI = f"\x1b[38;5;{THEME.styles['bar.marker'].color.number}m"


def _markers(colored: str) -> int:
    """Count marker cells in a colour-preserving capture.

    Must be a coloured capture. The marker is drawn with the bar's own fill
    glyph, so in plain text it is indistinguishable from any other filled cell
    — its colour is the only thing that identifies it, and no other theme style
    uses that colour. Passing a `no_color` capture here would silently count
    zero, so the tests that need this use `_capture_colored`.
    """
    return colored.count(_MARKER_ANSI)


_FILL_GLYPHS = (_FILL_GLYPH, "█")
_BAR_GLYPHS = (*_FILL_GLYPHS, "░")


def _bar_start(line: str) -> int:
    """Column of a row's first bar cell, whatever glyph happens to be drawn there.

    Not ``line.index("▓")``: on a narrow card the bar is a handful of cells, and
    the expected-pace marker can legitimately be sitting on the first one. The
    property under test is where the bar *starts*, not which glyph won that cell.
    """
    return min(line.index(glyph) for glyph in _BAR_GLYPHS if glyph in line)


class PercentFallbackRampTests(unittest.TestCase):
    """Boundaries of the no-pace fallback, exercised through the real entry point.

    Asserting against ``_style_for_signal(percent, None)`` rather than the
    private ``_percent_fallback_level`` keeps these tests on a path the app
    can actually reach: a window whose provider reports no reset timestamp.
    """

    def test_green_threshold(self) -> None:
        self.assertEqual(_style_for_signal(75, None), "bar.green")
        self.assertEqual(_style_for_signal(70, None), "bar.green")

    def test_yellow_threshold(self) -> None:
        self.assertEqual(_style_for_signal(45, None), "bar.yellow")
        self.assertEqual(_style_for_signal(40, None), "bar.yellow")

    def test_orange_threshold(self) -> None:
        self.assertEqual(_style_for_signal(25, None), "bar.orange")
        self.assertEqual(_style_for_signal(20, None), "bar.orange")

    def test_red_threshold(self) -> None:
        self.assertEqual(_style_for_signal(10, None), "bar.red")
        self.assertEqual(_style_for_signal(0, None), "bar.red")

    def test_none_returns_muted(self) -> None:
        self.assertEqual(_style_for_signal(None, None), "text.muted")

    def test_invalid_percent_is_stricter_than_the_old_ramp(self) -> None:
        """The pre-pace ramp returned green for 150; INV-3 says unknown."""
        self.assertEqual(_style_for_signal(150, None), "text.muted")


class PaceRampRenderingTests(unittest.TestCase):
    """Prove the pace ramp reaches the rendered table, not just the pure function.

    ``_capture`` renders with ``no_color=True``, so every other panel test in
    this file is blind to style. Without these, a call site left on the
    percent-only ramp would pass the whole suite.

    Each case also asserts what the no-pace fallback would return for the same
    percentage, so the test fails if the two ramps are ever collapsed into one.
    """

    now = datetime(2026, 8, 5, 12, 0, 0)

    def _percent_cell_color(self, snap: ProviderSnapshot, needle: str) -> object:
        console = Console(
            file=StringIO(),
            theme=THEME,
            force_terminal=True,
            width=80,
            color_system="256",
            _environ={"TERM": "xterm-256color"},
        )
        for segment in console.render(_provider_view(snap, self.now)):
            if needle in segment.text and segment.style is not None:
                return segment.style.color
        self.fail(f"no styled segment containing {needle!r} was rendered")

    def test_healthy_percent_burning_fast_renders_red(self) -> None:
        """60% left but nearly the whole window still to run: the old ramp said green."""
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="api",
            data={
                "five_hour_percent_left": 20.0,
                "five_hour_reset": "Resets in 4h 0m",
            },
        )
        self.assertEqual(self._percent_cell_color(snap, "20%"), THEME.styles["bar.red"].color)
        self.assertEqual(_style_for_signal(20.0, None), "bar.orange")

    def test_low_percent_at_end_of_window_is_not_red(self) -> None:
        """1% left 5 minutes before reset — David's motivating case."""
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="api",
            data={
                "five_hour_percent_left": 1.0,
                "five_hour_reset": "Resets in 5m",
            },
        )
        self.assertEqual(self._percent_cell_color(snap, "1.0%"), THEME.styles["bar.yellow"].color)
        self.assertEqual(_style_for_signal(1.0, None), "bar.red")

    def test_no_reset_falls_back_to_percent_ramp(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="api",
            data={"five_hour_percent_left": 85.0},
        )
        self.assertEqual(self._percent_cell_color(snap, "85%"), THEME.styles["bar.green"].color)


class SignalLevelTruthTableTests(unittest.TestCase):
    """Assert the TUI ramp against the shared cross-language truth table.

    The Swift half (``SignalLevelTests.swift``) reads the same file, so a ramp
    edit applied to only one surface fails on both. The fixture lives inside
    the SwiftPM test target because SwiftPM resources cannot reference files
    outside the target directory; see its header comment.
    """

    TRUTH_TABLE = (
        pathlib.Path(__file__).resolve().parents[1]
        / "app/GradusKit/Tests/GradusKitTests/Fixtures/signal-levels.json"
    )

    @staticmethod
    def _number(raw: object) -> float | None:
        """Translate the fixture's JSON encoding: null -> None, "nan" -> NaN."""
        if raw is None:
            return None
        if raw == "nan":
            return math.nan
        assert isinstance(raw, (int, float))
        return float(raw)

    def _cases(self) -> list[dict[str, object]]:
        self.assertTrue(
            self.TRUTH_TABLE.is_file(),
            f"shared truth table missing at {self.TRUTH_TABLE}",
        )
        cases = json.loads(self.TRUTH_TABLE.read_text())["cases"]
        self.assertGreaterEqual(
            len(cases), 15, "truth table shrank — boundary coverage was removed"
        )
        return cases

    def test_matches_shared_truth_table(self) -> None:
        for case in self._cases():
            percent = self._number(case["percent_left"])
            pace = self._number(case["pace_delta"])
            with self.subTest(percent=percent, pace=pace, why=case["why"]):
                self.assertEqual(signal_level(percent, pace), case["level"])

    def test_orange_or_worse_equals_window_warns(self) -> None:
        """A colored row and a notification can never contradict each other.

        This used to skip rows with no pace, because there the two genuinely
        differed: the ramp fell back to percentage and ``window_warns``
        returned False, so a window could render red and stay silent. Since
        2026-08-06 ``window_warns`` *is* this property, and the absence of that
        skip is what pins it. Mirrors
        ``SignalLevelTests.orangeOrWorseEqualsWindowWarns``.
        """
        checked_without_pace = 0
        for case in self._cases():
            percent = self._number(case["percent_left"])
            pace = self._number(case["pace_delta"])
            if percent is None or not math.isfinite(percent):
                continue
            if pace is None or not math.isfinite(pace):
                checked_without_pace += 1
            with self.subTest(percent=percent, pace=pace):
                alarming = case["level"] in ("orange", "red")
                self.assertEqual(
                    window_warns({"percent_left": percent, "pace_delta": pace}),
                    alarming,
                )
        self.assertGreater(
            checked_without_pace,
            0,
            "the fixture no longer covers a window without pace, "
            "which is the case this property used to fail on",
        )

    def test_style_mapping_covers_every_level(self) -> None:
        for case in self._cases():
            percent = self._number(case["percent_left"])
            pace = self._number(case["pace_delta"])
            style = _style_for_signal(percent, pace)
            expected = "text.muted" if case["level"] == "unknown" else f"bar.{case['level']}"
            with self.subTest(percent=percent, pace=pace):
                self.assertEqual(style, expected)
                self.assertIn(style, THEME.styles)


class PaceTruthTableTests(unittest.TestCase):
    """Assert `_format_pace_delta` against the shared cross-language truth table.

    The Swift pace-label test suite reads the same file, so a
    wording edit applied to only one surface fails on both. The fixture
    lives inside the SwiftPM test target because SwiftPM resources cannot
    reference files outside the target directory; see its header comment.
    """

    TRUTH_TABLE = (
        pathlib.Path(__file__).resolve().parents[1]
        / "app/GradusKit/Tests/GradusKitTests/Fixtures/pace-labels.json"
    )

    def _cases(self) -> list[dict[str, object]]:
        self.assertTrue(
            self.TRUTH_TABLE.is_file(),
            f"shared truth table missing at {self.TRUTH_TABLE}",
        )
        cases = json.loads(self.TRUTH_TABLE.read_text())["cases"]
        self.assertGreaterEqual(len(cases), 6, "truth table shrank — boundary coverage was removed")
        return cases

    def test_matches_shared_truth_table(self) -> None:
        for case in self._cases():
            delta = case["pace_delta"]
            with self.subTest(delta=delta, why=case["why"]):
                self.assertEqual(_format_pace_delta(delta), case["label"])


class PercentageBarTests(unittest.TestCase):
    def test_filled_bar_contains_block_chars(self) -> None:
        output = _capture(PercentageBar(68.0, "bar.green"), width=40)
        self.assertIn("▓", output)
        self.assertIn("█", output)
        self.assertIn("░", output)

    def test_none_renders_dots(self) -> None:
        output = _capture(PercentageBar(None, "text.muted"), width=30)
        self.assertIn("·", output)
        self.assertNotIn("▓", output)

    def test_zero_renders_all_empty(self) -> None:
        output = _capture(PercentageBar(0.0, "bar.red"), width=20)
        self.assertNotIn("▓", output)
        self.assertIn("░", output)

    def test_hundred_renders_all_filled(self) -> None:
        output = _capture(PercentageBar(100.0, "bar.green"), width=20)
        self.assertNotIn("░", output)
        self.assertIn("█", output)

    def test_expected_remaining_draws_one_marker_without_changing_bar_width(self) -> None:
        output = _capture(PercentageBar(72.0, "bar.green", expected_remaining=60.0), width=80)
        self.assertEqual(len(output.rstrip("\n")), 80)
        colored = _capture_colored(
            PercentageBar(72.0, "bar.green", expected_remaining=60.0), width=80
        )
        self.assertEqual(_markers(colored), 1)
        self.assertEqual(_marker_cells(72.0, 60.0, width=80), [48])

    def test_marker_lands_on_the_cell_it_names_not_the_next_one(self) -> None:
        """The index is a floor, not a round.

        ``expected_remaining`` names a boundary between two cells, and the cell
        claimed as the marker is the one to its *right*. Rounding up therefore
        put the mark a full cell past the boundary it was naming — at the
        14-cell width the dashboard actually draws, a 7-point error that made a
        provider look further ahead of pace than it was.
        """
        for expected, cell in ((61.0, 8), (75.0, 10), (99.0, 13), (100.0, 13)):
            with self.subTest(expected_remaining=expected):
                self.assertEqual(_marker_cells(80.0, expected, width=14), [cell])

    def test_marker_is_one_whole_cell_of_the_bars_own_fill_glyph(self) -> None:
        """Same glyph and same width as the bar, wherever it lands.

        This is the property the design turns on, and it is what three earlier
        attempts gave up. A thin sub-cell stroke resolves ~3x finer, but needs a
        different glyph per position — 2, 4 and 1 pixels of ink — so the marker
        changed thickness as it moved ("some of these blue bars are thinner than
        others too"), and its cell showed the terminal background through the
        gap ("black bar is STILL there"). Reusing the fill glyph means the
        marker cell inks exactly like its neighbours: nothing shows through, and
        the width never varies.
        """
        for expected in (10.0, 33.3, 50.0, 66.6, 99.9):
            with self.subTest(expected_remaining=expected):
                cells = _marker_cells(80.0, expected, width=14)
                self.assertEqual(len(cells), 1)
                rendered = _capture(
                    PercentageBar(80.0, "bar.green", expected_remaining=expected), width=14
                ).rstrip("\n")
                self.assertEqual(rendered[cells[0]], _FILL_GLYPH)

    def test_marker_resolution_is_one_cell(self) -> None:
        """Steps a whole cell at a time — the accepted cost of the above.

        Pinned so the tradeoff stays visible: if a future change reintroduces
        sub-cell strokes, this fails and whoever did it has to re-read why the
        marker is drawn the way it is.

        Counted on a coloured capture, because the marker is the fill glyph and
        a plain-text capture cannot see it at all — that spelled as `_capture`
        reports 5 distinct renderings for 14 positions, since only the cells
        that displace the `█` cap or a `░` track cell change the text.
        """
        width = 14
        rendered = {
            _capture_colored(
                PercentageBar(80.0, "bar.green", expected_remaining=v / 10), width=width
            )
            for v in range(1001)
        }
        self.assertEqual(len(rendered), width)

    def _marker_style(self, percent: float, expected_remaining: float) -> object:
        console = Console(
            file=StringIO(),
            theme=THEME,
            force_terminal=True,
            width=20,
            _environ={"TERM": "xterm-256color"},
        )
        rendered = next(
            PercentageBar(
                percent, "bar.green", expected_remaining=expected_remaining
            ).__rich_console__(console, console.options)
        )
        assert isinstance(rendered, Text)
        cells = _marker_cells(percent, expected_remaining, width=20)
        self.assertEqual(len(cells), 1)
        return next(span.style for span in rendered.spans if span.start <= cells[0] < span.end)

    def test_marker_never_paints_a_background(self) -> None:
        """Foreground only, on the fill and off it alike.

        Giving the marker cell a background colour was tried twice and rejected
        on sight both times: "this is bad", then "how is this getting worse every
        time!?". The bar's `▓` is a stipple, so a painted cell is the only solid
        one in a textured row. Recolouring the glyph instead keeps the texture.
        """
        for percent, where in ((100.0, "over the fill"), (20.0, "over the track")):
            with self.subTest(where=where):
                self.assertEqual(self._marker_style(percent, 84.0), "bar.marker")

    def test_marker_colour_is_not_any_fill_colour(self) -> None:
        """The marker is blue, which is deliberately off the tier ramp.

        David picked the colour; this test only pins the one property that
        makes it work as a mark -- that it is not any of the four fills. When
        the marker was `bar.red` it was the same colour as the fill on a red
        bar, a 1.00 contrast ratio, i.e. not there at all on the one row where
        knowing your pace matters most.
        """
        marker = THEME.styles["bar.marker"].color
        for tier in ("bar.green", "bar.yellow", "bar.orange", "bar.red"):
            with self.subTest(tier=tier):
                self.assertNotEqual(marker, THEME.styles[tier].color)

    def test_expected_remaining_preserves_fill_and_marker_styles(self) -> None:
        # At width 80 and 72% left the fill ends at cell 58, so 60.0 puts the
        # marker inside the fill and 84.0 puts it out on the empty track. Both
        # draw the fill and a marker styled identically -- the stroke does not
        # change how it is painted depending on what it crosses.
        for expected_remaining in (60.0, 84.0):
            with self.subTest(expected_remaining=expected_remaining):
                console = Console(
                    file=StringIO(),
                    theme=THEME,
                    force_terminal=True,
                    width=80,
                    no_color=True,
                    _environ={"TERM": "xterm-256color"},
                )
                rendered = next(
                    PercentageBar(
                        72.0, "bar.green", expected_remaining=expected_remaining
                    ).__rich_console__(console, console.options)
                )
                self.assertIsInstance(rendered, Text)
                assert isinstance(rendered, Text)
                self.assertTrue(any(span.style == "bar.green" for span in rendered.spans))
                self.assertTrue(any(span.style == "bar.marker" for span in rendered.spans))

    def test_missing_expected_remaining_keeps_existing_bar_output(self) -> None:
        original = _capture(PercentageBar(72.0, "bar.green"), width=80)
        without_marker = _capture(PercentageBar(72.0, "bar.green", None), width=80)
        self.assertEqual(without_marker, original)

    def test_nonfinite_expected_remaining_is_omitted(self) -> None:
        self.assertIsNone(_expected_remaining(72.0, float("nan")))
        self.assertIsNone(_expected_remaining(math.nan, 0.0))
        self.assertIsNone(_expected_remaining(math.inf, 0.0))
        self.assertIsNone(_expected_remaining(-math.inf, 0.0))
        self.assertIsNone(_expected_remaining(72.0, math.inf))
        self.assertIsNone(_expected_remaining(72.0, -math.inf))

    def test_expected_remaining_clamps_to_bar_bounds(self) -> None:
        self.assertEqual(_expected_remaining(80.0, -1.0), 100.0)
        self.assertEqual(_expected_remaining(20.0, 1.0), 0.0)


class UsageRowMarkerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = datetime(2026, 3, 14, 8, 22, 30)

    def test_valid_session_pace_renders_one_expected_remaining_marker(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="api",
            data={
                "five_hour_percent_left": 60.0,
                "five_hour_reset": "Resets in 2h 30m",
            },
        )
        output = _capture_colored(_provider_view(snap, self.now), width=80)
        self.assertEqual(_markers(output), 1)

    def test_missing_session_pace_renders_no_marker(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="api",
            data={"five_hour_percent_left": 60.0},
        )
        output = _capture_colored(_provider_view(snap, self.now), width=80)
        self.assertEqual(_markers(output), 0)

    def test_malformed_session_reset_renders_no_marker(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="api",
            data={
                "five_hour_percent_left": 60.0,
                "five_hour_reset": "Resets in 999999999999999999999999999999999999d",
            },
        )
        output = _capture_colored(_provider_view(snap, self.now), width=80)
        self.assertEqual(_markers(output), 0)


class PercentStrTests(unittest.TestCase):
    """Direct unit tests for the percent formatting helpers."""

    def test_values_below_ten_show_one_decimal(self) -> None:
        self.assertEqual(_percent_str(0.0), "0.0")
        self.assertEqual(_percent_str(5.5), "5.5")
        self.assertEqual(_percent_str(9.9), "9.9")

    def test_values_ten_and_above_show_integer(self) -> None:
        self.assertEqual(_percent_str(10.0), "10")
        self.assertEqual(_percent_str(10.4), "10")
        self.assertEqual(_percent_str(100.0), "100")

    def test_display_truncates_rather_than_rounding_up(self) -> None:
        """Remaining budget is never overstated.

        This is the rule the surfaces disagreed on until 2026-08-06: `47.8`
        showed 48% here and 47% on the phone. Truncation won because rounding
        up claims headroom that does not exist, and because it is what four of
        the five surfaces already did.
        """
        self.assertEqual(_percent_str(47.8), "47")
        self.assertEqual(_percent_str(99.9), "99")
        # Below ten the same rule applies one decimal down, so a value just
        # under the threshold stays in its band instead of rounding across it.
        self.assertEqual(_percent_str(9.99), "9.9")
        self.assertEqual(_percent_str(9.94), "9.9")

    def test_live_windows_below_one_percent_never_display_as_zero(self) -> None:
        """The defect that settled the sub-ten decimal rule.

        `percent_is_depleted` treats <= 0.5 as exhausted, so 0.6 through 0.9
        are live windows. Whole-number truncation renders every one of them as
        "0", which reads as exhausted -- and until 2026-08-06 spoke that way to
        VoiceOver on iOS, whose label was `Int(window.percentLeft)` as well.
        """
        # Expected strings are spelled out, not rebuilt from the input with the
        # same format spec: an expectation derived from its own input cannot
        # catch a formatting change.
        for percent, text in ((0.6, "0.6"), (0.7, "0.7"), (0.8, "0.8"), (0.9, "0.9")):
            with self.subTest(percent=percent):
                self.assertFalse(percent_is_depleted(percent))
                self.assertEqual(_percent_str(percent), text)
                self.assertNotEqual(_percent_str(percent), "0")

    def test_computed_percentages_do_not_lose_a_digit(self) -> None:
        """`100.0 - used` lands a true 9.1 at 9.099999999999994.

        Without the epsilon in `_truncated` the floor drops it to 9.0. Measured
        over the realistic producer range: 40 affected values below ten, 123
        overall.
        """
        self.assertEqual(_percent_str(100.0 - 90.9), "9.1")
        self.assertEqual(_percent_str(0.29 * 100), "29")

    def test_displayed_percentage_never_exceeds_the_actual_one(self) -> None:
        """The property truncation exists to guarantee, swept rather than spot-checked."""
        for thousandths in range(0, 100_001):
            percent = thousandths / 1000
            shown = float(_percent_str(percent))
            if shown > percent + 1e-9:
                self.fail(f"{percent} displayed as {shown}, claiming headroom that does not exist")

    def test_format_percent_value_none(self) -> None:
        self.assertEqual(_format_percent_value(None), "n/a")

    def test_format_percent_value_non_finite(self) -> None:
        self.assertEqual(_format_percent_value(math.nan), "n/a")
        self.assertEqual(_format_percent_value(math.inf), "n/a")

    def test_format_percent_value_edge_values(self) -> None:
        self.assertEqual(_format_percent_value(0.0), "0.0%")
        self.assertEqual(_format_percent_value(9.99), "9.9%")
        self.assertEqual(_format_percent_value(10.0), "10%")
        self.assertEqual(_format_percent_value(100.0), "100%")


class PercentFormatTruthTableTests(unittest.TestCase):
    """The Python half of the shared percent-format contract.

    `GradusKitTests/PercentFormatTests.swift` asserts the same rows against
    `GradusKit.percentText`, so a one-sided formatting edit fails on both
    sides. Same placement constraint as the signal-level table: it lives in the
    SwiftPM test target because SwiftPM resources cannot reference files
    outside the target directory.
    """

    FORMAT_TABLE = (
        pathlib.Path(__file__).resolve().parents[1]
        / "app/GradusKit/Tests/GradusKitTests/Fixtures/percent-format.json"
    )

    def _cases(self) -> list[dict[str, object]]:
        self.assertTrue(
            self.FORMAT_TABLE.is_file(),
            f"shared percent-format table missing at {self.FORMAT_TABLE}",
        )
        cases = json.loads(self.FORMAT_TABLE.read_text())["cases"]
        self.assertGreaterEqual(
            len(cases), 16, "format table shrank — boundary coverage was removed"
        )
        return cases

    def test_matches_shared_truth_table(self) -> None:
        for case in self._cases():
            percent = case["percent_left"]
            with self.subTest(percent=percent, why=case["why"]):
                actual = "n/a" if percent is None else _percent_str(float(percent))
                self.assertEqual(actual, case["text"])

    def test_table_pins_the_depleted_boundary(self) -> None:
        """Without the 0.5/0.6 pair the table cannot catch a return to `Int()`."""
        covered = {
            case["percent_left"] for case in self._cases() if case["percent_left"] is not None
        }
        self.assertIn(0.5, covered, "the depleted ceiling itself is untested")
        self.assertIn(0.6, covered, "the first live value above the ceiling is untested")


class ProviderPanelTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = datetime(2026, 3, 14, 8, 22, 30)
        self.codex_data = {
            "five_hour_percent_left": 68,
            "five_hour_reset": "Resets 1:16 PM (EDT)",
            "weekly_percent_left": 91,
            "weekly_reset": "Resets Mar 17 at 9 PM",
        }
        self.claude_data = {
            "session_percent_left": 73,
            "primary_reset": "Resets 1:16 PM (EDT)",
            "weekly_percent_left": 64,
            "secondary_reset": "Resets Mar 17 at 8 PM",
        }
        self.antigravity_data = {
            "five_hour_percent_left": 86,
            "five_hour_reset": "resets in 3h 19m",
            "weekly_percent_left": 96,
            "weekly_reset": "resets in 5d 18h",
        }
        self.copilot_data = {
            "premium_percent_left": 97.6,
            "premium_reset": "Resets Apr 01 12:00 AM",
        }

    def test_codex_panel_contains_labels_and_values(self) -> None:
        snap = ProviderSnapshot(name="Codex", ok=True, source="cli", data=self.codex_data)
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Codex", output)
        self.assertIn("5h", output)
        self.assertIn("1w", output)
        self.assertIn("68%", output)
        self.assertIn("91%", output)

    def test_copilot_panel_shows_monthly_metrics(self) -> None:
        snap = ProviderSnapshot(name="Copilot", ok=True, source="cli", data=self.copilot_data)
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Copilot", output)
        self.assertIn("mo", output)
        # Truncated, not rounded -- the raw value is 97.x.
        self.assertIn("97%", output)

    def test_opencode_panel_shows_three_decimal_zen_credit_only_when_present(self) -> None:
        data = {
            "five_hour_percent_left": 75,
            "weekly_percent_left": 90,
            "monthly_percent_left": 80,
            "zen_credit": 12.345,
        }
        snap = ProviderSnapshot(name="OpenCode Go", ok=True, source="api", data=data)
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("Zen credit", output)
        self.assertIn("$12.345", output)

        without_credit = ProviderSnapshot(
            name="OpenCode Go",
            ok=True,
            source="api",
            data={key: value for key, value in data.items() if key != "zen_credit"},
        )
        self.assertNotIn("Zen credit", _capture(_provider_view(without_credit, self.now), width=50))

    def test_codex_panel_shows_integer_credits_only_when_present(self) -> None:
        data = {
            "five_hour_percent_left": 75,
            "weekly_percent_left": 90,
            "credits": 2500,
        }
        snap = ProviderSnapshot(name="Codex", ok=True, source="cli", data=data)
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("Credits", output)
        self.assertIn("2,500", output)

        data_single = {
            "five_hour_percent_left": 75,
            "weekly_percent_left": 90,
            "credits": 125,
        }
        snap_single = ProviderSnapshot(name="Codex", ok=True, source="cli", data=data_single)
        output_single = _capture(_provider_view(snap_single, self.now), width=50)
        self.assertIn("Credits", output_single)
        self.assertIn("125", output_single)

        without_credits = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={key: value for key, value in data.items() if key != "credits"},
        )
        self.assertNotIn("Credits", _capture(_provider_view(without_credits, self.now), width=50))

        invalid_credits = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={"weekly_percent_left": 90, "credits": -10},
        )
        self.assertNotIn("Credits", _capture(_provider_view(invalid_credits, self.now), width=50))

    def test_claude_panel_shows_two_decimal_credit_balance_only_when_present(self) -> None:
        data = {
            "session_percent_left": 75,
            "weekly_percent_left": 90,
            "credit_balance": 87.75,
        }
        snap = ProviderSnapshot(name="Claude", ok=True, source="cli", data=data)
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("Credit", output)
        self.assertIn("$87.75", output)

        without_balance = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={key: value for key, value in data.items() if key != "credit_balance"},
        )
        self.assertNotIn("Credit", _capture(_provider_view(without_balance, self.now), width=50))

        negative_balance = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={"weekly_percent_left": 90, "credit_balance": -5.0},
        )
        self.assertNotIn("Credit", _capture(_provider_view(negative_balance, self.now), width=50))

    def test_provider_mismatch_and_unrelated_omit_credits(self) -> None:
        # Codex with zen_credit or credit_balance
        codex_mismatch = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={"weekly_percent_left": 90, "zen_credit": 12.345, "credit_balance": 50.0},
        )
        output = _capture(_provider_view(codex_mismatch, self.now), width=50)
        self.assertNotIn("Zen credit", output)
        self.assertNotIn("Credit", output)
        self.assertNotIn("Credits", output)

        # Claude with credits or zen_credit
        claude_mismatch = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={"weekly_percent_left": 90, "credits": 500, "zen_credit": 12.345},
        )
        output_claude = _capture(_provider_view(claude_mismatch, self.now), width=50)
        self.assertNotIn("Credits", output_claude)
        self.assertNotIn("Zen credit", output_claude)
        self.assertNotIn("Credit", output_claude)

        # Unrelated provider (Vibe) with credit keys
        vibe_mismatch = ProviderSnapshot(
            name="Vibe",
            ok=True,
            source="cli",
            data={"usage_percent": 20, "credit_balance": 10.0, "credits": 100},
        )
        output_vibe = _capture(_provider_view(vibe_mismatch, self.now), width=50)
        self.assertNotIn("Credit", output_vibe)
        self.assertNotIn("Credits", output_vibe)

    def test_panel_shows_decimal_for_fractional_percent_below_ten(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 5.5,
                "five_hour_reset": "Resets 1:16 PM (EDT)",
                "weekly_percent_left": 91,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("5.5%", output)
        self.assertIn("91%", output)

    def test_normal_rows_preserve_full_percentages_across_card_widths(self) -> None:
        # The Antigravity panel stays in normal mode because the non-zero C+G
        # window remains usable. That gives one card all three integer widths:
        # 0%, 87%, and 100%.
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets 9:22 AM",
                "weekly_percent_left": 100,
                "weekly_reset": "Resets Mar 21 at 8:22 AM",
                "third_party_five_hour_percent_left": 87,
                "third_party_five_hour_reset": "Resets 9:22 AM",
            },
        )
        for width in (44, 40, 30):
            with self.subTest(width=width):
                output = _capture(_provider_view(snap, self.now), width=width)
                self.assertIn("0.0%", output)
                self.assertIn("87%", output)
                self.assertIn("100%", output)

    def test_normal_row_bar_shrinks_to_zero_before_percentage_is_clipped(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets 9:22 AM",
                "weekly_percent_left": 100,
                "weekly_reset": "Resets Mar 21 at 8:22 AM",
                "third_party_five_hour_percent_left": 87,
                "third_party_five_hour_reset": "Resets 9:22 AM",
            },
        )
        wide = _capture(_provider_view(snap, self.now), width=100)
        narrow = _capture(_provider_view(snap, self.now), width=68)

        self.assertIn("▓", wide)
        self.assertNotIn("▓", narrow)
        self.assertNotIn("░", narrow)
        self.assertIn("0.0%", narrow)
        self.assertIn("87%", narrow)
        self.assertIn("100%", narrow)

    def test_normal_row_bars_share_card_level_start_and_end_columns(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 50,
                "five_hour_reset": "Resets 9:22 AM",
                "weekly_percent_left": 75,
                "weekly_reset": "Resets Mar 21 at 8:22 AM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=100)
        usage_lines = [line for line in output.splitlines() if "5h" in line or "1w" in line]
        self.assertEqual(len(usage_lines), 2)

        # Filled blocks begin at the bar's common left edge; reset text starts
        # immediately after its common right edge.
        self.assertEqual(_bar_start(usage_lines[0]), _bar_start(usage_lines[1]))
        self.assertEqual(usage_lines[0].index("09:22"), usage_lines[1].index("Mar 21"))

    def test_depleted_rows_keep_reset_text_at_normal_bar_boundary(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets 9:22 AM",
                "weekly_percent_left": 0,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=60)
        self.assertIn("0.0%", output)
        self.assertIn("09:22", output)
        self.assertIn("Mar 17 21:00", output)
        self.assertIn("empty", output)
        self.assertNotIn("▓", output)

    def test_generic_card_preserves_key_value_layout_without_usage_bar(self) -> None:
        snap = ProviderSnapshot(
            name="Custom",
            ok=True,
            source="script",
            data={"account": "team", "remaining": "unknown"},
        )
        output = _capture(_provider_view(snap, self.now), width=40)

        self.assertIn("status", output)
        self.assertIn("source", output)
        self.assertIn("script", output)
        self.assertIn("team", output)
        self.assertIn("unknown", output)
        self.assertNotIn("▓", output)

    def test_error_card_remains_a_message_without_usage_bar(self) -> None:
        snap = ProviderSnapshot(name="Claude", ok=False, source="cli", error="connection timeout")
        output = _capture(_provider_view(snap, self.now), width=44)

        self.assertIn("error:", output)
        self.assertIn("connection timeout", output)
        self.assertNotIn("▓", output)

    def test_auth_card_remains_a_message_without_usage_bar(self) -> None:
        snap = ProviderSnapshot(name="Claude", ok=False, source="cli", error="login required")
        output = _capture(_provider_view(snap, self.now, auth_fix_key="2"), width=44)

        self.assertIn("auth error", output)
        self.assertIn("[2]", output)
        self.assertIn("to fix", output)
        self.assertNotIn("▓", output)

    def test_claude_panel_hides_absent_five_hour_row(self) -> None:
        for weekly in (91, 0):
            for include_key in (False, True):
                with self.subTest(weekly=weekly, include_key=include_key):
                    data = {"weekly_percent_left": weekly, "secondary_reset": "Resets 9 PM"}
                    if include_key:
                        data["session_percent_left"] = None
                    snap = ProviderSnapshot(name="Claude", ok=True, source="cli", data=data)
                    output = _capture(_provider_view(snap, self.now), width=44)
                    self.assertIn("Claude", output)
                    self.assertIn("1w", output)
                    self.assertNotRegex(output, r"\b5h\b")
                    self.assertNotIn("n/a", output)

    def test_claude_panel_keeps_reported_five_hour_row(self) -> None:
        for percent in (0, 80, 100):
            with self.subTest(percent=percent):
                snap = ProviderSnapshot(
                    name="Claude",
                    ok=True,
                    source="cli",
                    data={"session_percent_left": percent, "weekly_percent_left": 91},
                )
                output = _capture(_provider_view(snap, self.now), width=44)
                self.assertRegex(output, r"\b5h\b")
                self.assertIn("1w", output)

    def test_claude_panel_shows_fable_weekly_row_when_reported(self) -> None:
        for percent in (0, 55, 100):
            with self.subTest(percent=percent):
                snap = ProviderSnapshot(
                    name="Claude",
                    ok=True,
                    source="cli",
                    data={
                        "weekly_percent_left": 42,
                        "fable_percent_left": percent,
                        "fable_reset": "Resets 9 PM",
                    },
                )
                output = _capture(_provider_view(snap, self.now), width=44)
                self.assertIn("1w", output)
                self.assertRegex(output, rf"\bFab\s+{re.escape(_percent_str(percent))}%")

    def test_exhausted_fable_does_not_deplete_or_delay_claude(self) -> None:
        snap = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={
                "weekly_percent_left": 42,
                "secondary_reset": "2026-04-21T00:00:00Z",
                "fable_percent_left": 0,
                "fable_reset": "2026-05-30T00:00:00Z",
            },
        )
        self.assertFalse(ui_module._provider_is_empty(snap, self.now))
        depleted = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={**snap.data, "weekly_percent_left": 0},
        )
        self.assertTrue(ui_module._provider_is_empty(depleted, self.now))
        weekly_row = next(
            line
            for line in _capture(build_dashboard([depleted], self.now, 30), width=100).splitlines()
            if " 1w " in line
        )
        self.assertIn("2026-04-21", weekly_row)
        self.assertIn("empty", weekly_row)

    def test_claude_panel_hides_absent_fable_row(self) -> None:
        snap = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={"weekly_percent_left": 42, "fable_percent_left": None},
        )
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("1w", output)
        self.assertNotIn("Fab", output)

    def test_codex_panel_hides_absent_five_hour_row(self) -> None:
        # When the provider reports no 5h data (percent is None), the row is
        # omitted entirely rather than rendered as "n/a".
        data = {
            "five_hour_percent_left": None,
            "five_hour_reset": None,
            "weekly_percent_left": 91,
            "weekly_reset": "Resets Mar 17 at 9 PM",
        }
        snap = ProviderSnapshot(name="Codex", ok=True, source="cli", data=data)
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Codex", output)
        self.assertIn("1w", output)
        self.assertIn("91%", output)
        self.assertFalse(
            any(re.search(r"\b5h\b", line) for line in output.splitlines()),
            "Expected no '5h' row when five_hour_percent_left is None",
        )
        self.assertNotIn("n/a", output)

    def test_codex_panel_shows_five_hour_row_when_present(self) -> None:
        # Restoration path: when the provider DOES report 5h data, the row
        # renders normally.
        data = {
            "five_hour_percent_left": 80.0,
            "five_hour_reset": "Resets 9 PM",
            "weekly_percent_left": 91,
            "weekly_reset": "Resets Mar 17 at 9 PM",
        }
        snap = ProviderSnapshot(name="Codex", ok=True, source="cli", data=data)
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Codex", output)
        self.assertTrue(
            any(re.search(r"\b5h\b", line) for line in output.splitlines()),
            "Expected a '5h' row when five_hour_percent_left is present",
        )
        self.assertIn("80%", output)

    def test_codex_provider_is_empty_native_fully_depleted(self) -> None:
        data = {
            "five_hour_percent_left": 0.0,
            "five_hour_reset": "Resets 9 PM",
            "weekly_percent_left": 0.0,
            "weekly_reset": "Resets Mar 17 at 9 PM",
        }
        snap = ProviderSnapshot(name="Codex", ok=True, source="cli", data=data)
        self.assertTrue(_provider_is_empty(snap, self.now))

    def test_codex_provider_is_empty_single_native_window_depleted(self) -> None:
        # five_hour and weekly are tranches of ONE quota, so either hitting 0%
        # empties the provider regardless of the other window's capacity.
        data = {
            "five_hour_percent_left": 0.0,
            "five_hour_reset": "Resets 1:16 PM",
            "weekly_percent_left": 88,
            "weekly_reset": "Resets Mar 17 at 9 PM",
        }
        snap = ProviderSnapshot(name="Codex", ok=True, source="cli", data=data)
        self.assertTrue(_provider_is_empty(snap, self.now))

    def test_claude_panel_contains_labels(self) -> None:
        snap = ProviderSnapshot(name="Claude", ok=True, source="cli", data=self.claude_data)
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Claude", output)
        self.assertIn("5h", output)
        self.assertIn("1w", output)
        self.assertIn("73%", output)

    def test_antigravity_panel_shows_five_hour_and_weekly(self) -> None:
        # Antigravity (agy) is now a first-class provider: grouped quota with a
        # 5-hour and a weekly window for the Gemini model group.
        snap = ProviderSnapshot(
            name="Antigravity", ok=True, source="cli", data=self.antigravity_data
        )
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Antigravity", output)
        self.assertNotIn("Gemini", output)
        self.assertIn("5h", output)
        self.assertIn("1w", output)
        self.assertIn("86%", output)
        self.assertIn("96%", output)

    def test_antigravity_active_cg_windows_render_with_reset_and_pace(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                **self.antigravity_data,
                "third_party_five_hour_percent_left": 55,
                "third_party_five_hour_reset": "Resets 9:22 AM",
                "third_party_weekly_percent_left": 72,
                "third_party_weekly_reset": "Resets Mar 21 at 8:22 AM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=80)
        self.assertIn("cg5", output)
        self.assertIn("cg1w", output)
        self.assertIn("55%", output)
        self.assertIn("72%", output)
        self.assertIn("09:22", output)
        self.assertIn("Mar 21 08:22", output)
        self.assertTrue(any(token in output for token in ("ahead", "behind", "on pace", "n/a")))

    def test_antigravity_shows_cg_windows_at_exactly_hundred(self) -> None:
        # A fully unused C+G pool (100% remaining) is still real, trackable
        # quota -- it must render like any other window, not be hidden as
        # "idle".
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                **self.antigravity_data,
                "third_party_five_hour_percent_left": 100.0,
                "third_party_five_hour_reset": "Resets 9:22 AM",
                "third_party_weekly_percent_left": 100,
                "third_party_weekly_reset": "Resets Mar 21 at 8:22 AM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("cg5", output)
        self.assertIn("cg1w", output)
        self.assertEqual(output.count("100%"), 2)

    def test_antigravity_cg_fractional_value_truncates_rather_than_reaching_hundred(self) -> None:
        # A near-full pool (99.9% raw) is a genuinely different value from an
        # exactly-100% one, and since 2026-08-06 it displays as one: truncation
        # keeps it at "99%" rather than rounding up to a "100%" that would
        # claim the pool is untouched. Only an exact 100.0 reads as full.
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                **self.antigravity_data,
                "third_party_five_hour_percent_left": 99.9,
                "third_party_five_hour_reset": "Resets 9:22 AM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=44)
        cg5_lines = [line for line in output.splitlines() if "cg5" in line and "cg1w" not in line]
        self.assertTrue(cg5_lines, "expected a cg5 row in the output")
        self.assertIn("99%", cg5_lines[0])

    def test_antigravity_omits_missing_or_malformed_cg_windows_independently(self) -> None:
        for invalid_value in (None, "unknown"):
            with self.subTest(invalid_value=invalid_value):
                data = {
                    **self.antigravity_data,
                    "third_party_weekly_percent_left": 64,
                    "third_party_weekly_reset": "Resets Mar 21 at 8:22 AM",
                }
                if invalid_value is not None:
                    data["third_party_five_hour_percent_left"] = invalid_value
                snap = ProviderSnapshot(name="Antigravity", ok=True, source="cli", data=data)
                output = _capture(_provider_view(snap, self.now), width=44)
                self.assertNotIn("cg5", output)
                self.assertIn("cg1w", output)
                self.assertIn("64%", output)

    def test_antigravity_depleted_gemini_does_not_hide_usable_cg_rows(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets 9:22 AM",
                "weekly_percent_left": 0,
                "weekly_reset": "Resets Mar 21 at 8:22 AM",
                "third_party_five_hour_percent_left": 42,
                "third_party_five_hour_reset": "Resets 9:22 AM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=100)
        self.assertIn("cg5", output)
        self.assertIn("42%", output)
        cg_line = next(line for line in output.splitlines() if "cg5" in line)
        self.assertTrue(any(glyph in cg_line for glyph in _FILL_GLYPHS))
        self.assertNotIn("empty", output.split("cg5")[0])

    def test_antigravity_cg_rows_remain_readable_at_44_columns(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                **self.antigravity_data,
                "third_party_five_hour_percent_left": 55,
                "third_party_weekly_percent_left": 72,
            },
        )
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("cg5", output)
        self.assertIn("cg1w", output)
        self.assertTrue(all(len(line) <= 44 for line in output.splitlines()))

    def test_antigravity_cg_warning_adds_badge_without_changing_gemini_rows(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                **self.antigravity_data,
                "third_party_five_hour_percent_left": 0,
                "third_party_five_hour_reset": "Resets 9:22 AM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Antigravity !", output)
        self.assertIn("5h", output)
        self.assertIn("1w", output)
        self.assertIn("86%", output)
        self.assertIn("96%", output)

    def test_error_panel_shows_error_message(self) -> None:
        snap = ProviderSnapshot(name="Claude", ok=False, source="cli", error="connection timeout")
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Claude", output)
        self.assertIn("error", output)
        self.assertIn("connection timeout", output)

    def test_vibe_panel_shows_monthly_usage(self) -> None:
        snap = ProviderSnapshot(
            name="Vibe",
            ok=True,
            source="api",
            data={
                "usage_percent": 1.17,
                "reset_at": "Resets Apr 30 at 8:00 PM",
                "payg_enabled": False,
            },
        )
        output = _capture(_provider_view(snap, self.now), width=44)
        self.assertIn("Mistral", output)
        self.assertIn("API", output)
        # 1.17% used leaves 98.83, which truncates to 98 rather than rounding to 99.
        self.assertIn("98%", output)

    def test_empty_view_codex_weekly_zero(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 72,
                "five_hour_reset": "Resets 1:16 PM",
                "weekly_percent_left": 0,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=70)
        # both rows show "until"; no bars anywhere — 5h is still blocked by 1w
        self.assertIn("empty", output)
        self.assertIn("1w", output)
        self.assertIn("5h", output)
        self.assertNotIn("▓", output)
        self.assertNotIn("72%", output)

    def test_empty_view_codex_five_hour_zero(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets 1:16 PM",
                "weekly_percent_left": 88,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=70)
        # both rows show "until"; 1w's 88% is irrelevant — blocked by 5h
        self.assertIn("empty", output)
        self.assertIn("5h", output)
        self.assertIn("1w", output)
        self.assertNotIn("▓", output)
        self.assertNotIn("88%", output)

    def test_empty_view_codex_weekly_zero_without_five_hour(self) -> None:
        # Weekly depleted and the 5h window absent: the depleted view shows
        # the 1w row only — the 5h row is omitted entirely, not "n/a".
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": None,
                "five_hour_reset": None,
                "weekly_percent_left": 0,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=70)
        self.assertIn("empty", output)
        self.assertIn("1w", output)
        self.assertFalse(
            any(re.search(r"\b5h\b", line) for line in output.splitlines()),
            "Expected no '5h' row in depleted view when five_hour_percent_left is None",
        )
        self.assertNotIn("n/a", output)

    def test_empty_view_antigravity_requires_both_zero(self) -> None:
        # 5h=0 but weekly has usage → normal view
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 83,
                "weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=100)
        self.assertNotIn("empty", output)
        self.assertIn("▓", output)

    def test_empty_view_antigravity_both_zero(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 0,
                "weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=100)
        self.assertIn("empty", output)
        self.assertIn("5h", output)
        self.assertIn("1w", output)
        self.assertNotIn("▓", output)

    def test_empty_view_antigravity_includes_depleted_cg_rows(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 0,
                "weekly_reset": "Resets Mar 15 at 06:45",
                "third_party_five_hour_percent_left": 0,
                "third_party_five_hour_reset": "Resets at 23:58",
                "third_party_weekly_percent_left": 0,
                "third_party_weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("cg5", output)
        self.assertIn("cg1w", output)
        self.assertIn("empty", output)
        self.assertNotIn("▓", output)

    def test_empty_view_antigravity_five_hour_pair_both_zero(self) -> None:
        # Regression: native 5h and third-party cg5 both at 0% block all
        # usage right now even though the 1w windows still have capacity.
        # Previously this required *every* window to be zero before the
        # provider switched to the depleted view.
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 45,
                "weekly_reset": "Resets Mar 15 at 06:45",
                "third_party_five_hour_percent_left": 0,
                "third_party_five_hour_reset": "Resets at 23:58",
                "third_party_weekly_percent_left": 60,
                "third_party_weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        self.assertTrue(_provider_is_empty(snap, self.now))
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("empty", output)
        self.assertNotIn("▓", output)

    def test_empty_view_antigravity_weekly_pair_both_zero(self) -> None:
        # Same rule, applied to the 1w pair: native weekly and cg1w both at
        # 0% block usage even though the 5h windows still have capacity.
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 35,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 0,
                "weekly_reset": "Resets Mar 15 at 06:45",
                "third_party_five_hour_percent_left": 50,
                "third_party_five_hour_reset": "Resets at 23:58",
                "third_party_weekly_percent_left": 0,
                "third_party_weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        self.assertTrue(_provider_is_empty(snap, self.now))
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("empty", output)
        self.assertNotIn("▓", output)

    def test_empty_view_antigravity_cross_window_both_pools_blocked(self) -> None:
        # Regression: each pool (native, third-party) is blocked the moment
        # EITHER of its own windows hits 0% -- so native 5h=0% blocks the
        # native pool even with weekly capacity left, and third-party
        # weekly=0% blocks the third-party pool even with 5h capacity left.
        # Both pools blocked, via different windows, still means you can't
        # use agy at all right now.
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 50,
                "weekly_reset": "Resets Mar 15 at 06:45",
                "third_party_five_hour_percent_left": 50,
                "third_party_five_hour_reset": "Resets at 23:58",
                "third_party_weekly_percent_left": 0,
                "third_party_weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        self.assertTrue(_provider_is_empty(snap, self.now))
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("empty", output)
        self.assertNotIn("▓", output)

    def test_empty_view_antigravity_cross_window_both_pools_blocked_reverse(self) -> None:
        # Symmetric case: third-party 5h=0% blocks the third-party pool,
        # native weekly=0% blocks the native pool.
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 50,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 0,
                "weekly_reset": "Resets Mar 15 at 06:45",
                "third_party_five_hour_percent_left": 0,
                "third_party_five_hour_reset": "Resets at 23:58",
                "third_party_weekly_percent_left": 50,
                "third_party_weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        self.assertTrue(_provider_is_empty(snap, self.now))
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("empty", output)
        self.assertNotIn("▓", output)

    def test_empty_view_antigravity_only_one_pool_blocked_stays_normal(self) -> None:
        # Negative case: native pool blocked (5h=0%) but the third-party pool
        # has capacity in both windows -- third-party is independently
        # usable, so the provider must not flip to the depleted view.
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 50,
                "weekly_reset": "Resets Mar 15 at 06:45",
                "third_party_five_hour_percent_left": 40,
                "third_party_five_hour_reset": "Resets at 23:58",
                "third_party_weekly_percent_left": 60,
                "third_party_weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        self.assertFalse(_provider_is_empty(snap, self.now))
        output = _capture(_provider_view(snap, self.now), width=100)
        self.assertNotIn("empty", output)
        self.assertIn("▓", output)

    def test_empty_view_antigravity_only_third_party_pool_blocked_stays_normal(self) -> None:
        # Symmetric case: third-party pool blocked (cg5=0%) but the native
        # pool has capacity in both windows -- native is independently
        # usable, so the provider must not flip to the depleted view.
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 40,
                "five_hour_reset": "Resets at 23:58",
                "weekly_percent_left": 60,
                "weekly_reset": "Resets Mar 15 at 06:45",
                "third_party_five_hour_percent_left": 0,
                "third_party_five_hour_reset": "Resets at 23:58",
                "third_party_weekly_percent_left": 50,
                "third_party_weekly_reset": "Resets Mar 15 at 06:45",
            },
        )
        self.assertFalse(_provider_is_empty(snap, self.now))
        output = _capture(_provider_view(snap, self.now), width=100)
        self.assertNotIn("empty", output)
        self.assertIn("▓", output)

    def test_empty_view_antigravity_blocking_reset_is_scoped_per_pool(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0,
                "five_hour_reset": "Resets at 10:00",
                "weekly_percent_left": 50,
                "weekly_reset": "Resets Mar 18 at 06:45",
                "third_party_five_hour_percent_left": 60,
                "third_party_five_hour_reset": "Resets at 23:58",
                "third_party_weekly_percent_left": 0,
                "third_party_weekly_reset": "Resets at 12:00",
            },
        )
        self.assertTrue(_provider_is_empty(snap, self.now))
        output = _capture(_provider_view(snap, self.now), width=70)
        row_labels = ("5h", "1w", "cg5", "cg1w")
        lines = {
            label: line
            for line in output.splitlines()
            for label in row_labels
            if re.search(rf"\b{label}\b", line)
        }
        self.assertIn("10:00", lines["1w"])
        self.assertNotIn("12:00", lines["1w"])
        self.assertIn("12:00", lines["cg5"])
        self.assertNotIn("10:00", lines["cg5"])

    def test_empty_view_claude_weekly_zero(self) -> None:
        snap = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={
                "session_percent_left": 65,
                "primary_reset": "Resets 3:00 PM",
                "weekly_percent_left": 0,
                "secondary_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=70)
        self.assertIn("empty", output)
        self.assertIn("1w", output)
        self.assertIn("5h", output)
        self.assertNotIn("▓", output)
        self.assertNotIn("65%", output)

    def test_empty_view_claude_five_hour_zero(self) -> None:
        snap = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={
                "session_percent_left": 0,
                "primary_reset": "Resets 3:00 PM",
                "weekly_percent_left": 91,
                "secondary_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=70)
        self.assertIn("empty", output)
        self.assertIn("5h", output)
        self.assertIn("1w", output)
        self.assertNotIn("▓", output)
        self.assertNotIn("91%", output)

    def test_empty_view_copilot(self) -> None:
        snap = ProviderSnapshot(
            name="Copilot",
            ok=True,
            source="cli",
            data={
                "premium_percent_left": 0,
                "premium_reset": "Resets Apr 01 at 12:00 AM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=68)
        self.assertIn(" !", output)
        self.assertIn("mo", output)
        self.assertIn("empty", output)
        self.assertNotIn("░", output)
        self.assertNotIn("▓", output)

    def test_empty_view_copilot_fractional_rounds_to_zero(self) -> None:
        snap = ProviderSnapshot(
            name="Copilot [HTTP]",
            ok=True,
            source="http",
            data={
                "premium_percent_left": 0.4,
                "premium_reset": "Resets Apr 01 at 12:00 AM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=68)
        self.assertIn(" !", output)
        self.assertIn("mo", output)
        self.assertIn("empty", output)
        self.assertNotIn("░", output)
        self.assertNotIn("▓", output)

    def test_empty_view_vibe(self) -> None:
        snap = ProviderSnapshot(
            name="Vibe",
            ok=True,
            source="api",
            data={
                "usage_percent": 100,
                "reset_at": "Resets Apr 30 at 8:00 PM",
            },
        )
        output = _capture(_provider_view(snap, self.now), width=70)
        self.assertIn("Mistral", output)
        self.assertIn("API", output)
        self.assertIn("empty", output)
        self.assertNotIn("▓", output)

    def test_cached_shows_offline_in_title(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli (cached)",
            data=self.codex_data,
            cached_since=datetime(2026, 3, 14, 8, 19, 0),
        )
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("offline", output)
        self.assertIn("3m", output)

    def test_rate_limited_claude_shows_cached_values_not_credentials_error(self) -> None:
        snap = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="snapshot (cached)",
            data={"session_percent_left": 98.0, "primary_reset": "Resets in 1h"},
            error="HTTP 429",
            cached_since=datetime(2026, 3, 14, 8, 8, 0),
        )
        output = _capture(_provider_view(snap, self.now), width=70)
        self.assertIn("rate limited; cached 14m", output)
        self.assertIn("98%", output)
        self.assertNotIn("auth error", output)

    def test_graced_antigravity_shows_its_values_and_says_retrying(self) -> None:
        """The promoted grace entry must keep both its numbers and its reason.

        `carried_failure` now promotes a graced entry to ok/cached so the
        reader stops discarding the values the writer retained.  That promotion
        routes it past the `not snapshot.ok` retry panel below, so without a
        title branch the card would silently relabel itself the generic
        "offline" -- swapping the panel's missing numbers for a missing reason.
        """
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="snapshot (cached)",
            data={"five_hour_percent_left": 62.0, "five_hour_reset": "Resets 9:22 AM"},
            error=ANTIGRAVITY_AUTH_RETRY_MESSAGE,
            cached_since=datetime(2026, 3, 14, 8, 8, 0),
        )
        output = _capture(_provider_view(snap, self.now, auth_fix_key="1"), width=70)
        self.assertIn("retrying; cached 14m", output)
        self.assertIn("62%", output)
        self.assertNotIn("offline", output)
        # Still no call to action: the grace window is the retry, not the user's job.
        self.assertNotIn("auth error", output)

    def test_stale_panel_shows_yellow_message(self) -> None:
        snap = ProviderSnapshot(
            name="Claude",
            ok=False,
            source="api",
            error="stale — offline for 7m",
        )
        output = _capture(_provider_view(snap, self.now), width=50)
        self.assertIn("stale", output)
        self.assertIn("7m", output)
        # Stale panels should NOT show "error:" prefix
        self.assertNotIn("error:", output)


class DashboardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = datetime(2026, 3, 14, 8, 22, 30)
        self.codex_snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 68,
                "five_hour_reset": "Resets 1:16 PM (EDT)",
                "weekly_percent_left": 91,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        self.claude_snap = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={
                "session_percent_left": 73,
                "primary_reset": "Resets 1:16 PM (EDT)",
                "weekly_percent_left": 64,
                "secondary_reset": "Resets Mar 17 at 8 PM",
            },
        )

    def test_dashboard_shows_header_and_footer(self) -> None:
        dashboard = build_dashboard([self.codex_snap], self.now, 30)
        output = _capture(dashboard, width=80)
        self.assertIn("Gradus", output)
        self.assertIn("updated 08:22 · just now", output)
        self.assertIn("q quit", output)
        self.assertIn("s sort: Name A-Z", output)

    def test_dashboard_updating_badge(self) -> None:
        dashboard = build_dashboard(
            [self.codex_snap], self.now, 0, updating=True, update_elapsed=1.4
        )
        output = _capture(dashboard, width=80)
        self.assertIn("refreshing 1.4s", output)

    def test_single_panel_at_narrow_width(self) -> None:
        dashboard = build_dashboard([self.codex_snap], self.now, 30)
        output = _capture(dashboard, width=50)
        self.assertIn("Codex", output)


class LoadingScreenTests(unittest.TestCase):
    def test_loading_screen_content(self) -> None:
        screen = build_loading_screen("Fetching data...", 2.3)
        output = _capture(screen, width=80)
        self.assertIn("starting 2.3s", output)
        self.assertIn("Fetching data...", output)


class FormatResetDisplayTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = datetime(2026, 3, 14, 8, 22, 30)

    def test_normalizes_24_hour_same_day_times(self) -> None:
        value = _format_reset_display("Resets 13:16", self.now)
        self.assertEqual(value, "13:16")

    def test_normalizes_relative_times(self) -> None:
        value = _format_reset_display("Resets in 2h 14m", self.now)
        self.assertEqual(value, "10:36")

    def test_normalizes_date_stamped_provider_formats(self) -> None:
        cases = {
            "Resets on Mar 18, 9:00AM": "Mar 18 09:00",
            "resets 03:09 on 17 Mar": "Mar 17 03:09",
            "Resets Mar 17 at 4 pm": "Mar 17 16:00",
            "Resets 10pm (EDT)": "22:00",
        }
        for raw, expected in cases.items():
            with self.subTest(raw=raw):
                self.assertEqual(_format_reset_display(raw, self.now), expected)


class RenderJsonTests(unittest.TestCase):
    def test_includes_canonical_reset_display_fields(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        snapshots = [
            ProviderSnapshot(
                name="Codex",
                ok=True,
                source="cli",
                data={
                    "five_hour_percent_left": 68,
                    "five_hour_reset": "Resets 1:16 PM (EDT)",
                    "weekly_percent_left": 91,
                    "weekly_reset": "Resets Mar 17 at 9 PM",
                },
            ),
            ProviderSnapshot(
                name="Claude",
                ok=True,
                source="cli",
                data={
                    "session_percent_left": 73,
                    "primary_reset": "Resets 1:16 PM (EDT)",
                    "weekly_percent_left": 64,
                    "secondary_reset": "Resets Mar 17 at 8 PM",
                },
            ),
        ]

        payload = json.loads(render_json(snapshots, now))

        codex = next(p for p in payload["providers"] if p["name"] == "Codex")
        claude = next(p for p in payload["providers"] if p["name"] == "Claude")

        self.assertEqual(codex["display"]["five_hour_reset_display"], "13:16")
        self.assertEqual(codex["display"]["weekly_reset_display"], "Mar 17 21:00")
        self.assertEqual(claude["display"]["five_hour_reset_display"], "13:16")
        self.assertEqual(claude["display"]["weekly_reset_display"], "Mar 17 20:00")

    def test_render_json_data_is_safe_allowlist(self) -> None:
        # INV-1: render_json must project snap.data through the same
        # SAFE_DATA_KEYS allowlist the persisted snapshot uses — no raw
        # identity/credential/debug fields may leak onto the --json surface.
        now = datetime(2026, 3, 14, 8, 22, 30)
        snap = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "account_email": "leak@example.com",
                "raw_text": "SECRET-RAW-BODY",
                "five_hour_percent_left": 42,
            },
            debug_detail="SECRET-DEBUG-DETAIL raw body tail",
        )

        raw_output = render_json([snap], now)
        payload = json.loads(raw_output)

        provider = next(p for p in payload["providers"] if p["name"] == "Antigravity")
        self.assertTrue(set(provider["data"]).issubset(SAFE_DATA_KEYS))
        self.assertNotIn("account_email", provider["data"])
        self.assertNotIn("raw_text", provider["data"])
        self.assertEqual(provider["data"]["five_hour_percent_left"], 42)

        self.assertNotIn("SECRET-RAW-BODY", raw_output)
        self.assertNotIn("SECRET-DEBUG-DETAIL", raw_output)

        for entry in payload["providers"]:
            self.assertNotIn("debug_detail", entry)


class SharedLabelAlignmentTests(unittest.TestCase):
    """Verify that all windowed providers use the same label pipeline."""

    def test_codex_and_claude_share_same_labels(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        codex_snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 68,
                "five_hour_reset": "Resets 1:16 PM (EDT)",
                "weekly_percent_left": 91,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        claude_snap = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={
                "session_percent_left": 73,
                "primary_reset": "Resets 1:16 PM (EDT)",
                "weekly_percent_left": 64,
                "secondary_reset": "Resets Mar 17 at 8 PM",
            },
        )

        dashboard = build_dashboard([codex_snap, claude_snap], now, 30)
        output = _capture(dashboard, width=92)

        # Each window label appears once per provider (2 providers → 2 occurrences each)
        for label in ("5h", "1w"):
            self.assertEqual(
                output.count(label),
                2,
                f"Expected label '{label}' to appear exactly 2 times",
            )


class NoANSIRegressionTests(unittest.TestCase):
    """Verify the rendering pipeline never emits raw ANSI escape codes."""

    def _assert_no_ansi(self, output: str) -> None:
        self.assertNotIn("\033[", output, "Raw ANSI escape found in captured output")

    def test_provider_panel_no_ansi_in_captured_output(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        for name, data in (
            ("Codex", {"five_hour_percent_left": 50, "weekly_percent_left": 80}),
            ("Claude", {"session_percent_left": 30, "weekly_percent_left": 90}),
            ("Antigravity", {"five_hour_percent_left": 75, "weekly_percent_left": 60}),
            ("Copilot", {"premium_percent_left": 95.0}),
        ):
            with self.subTest(provider=name):
                snap = ProviderSnapshot(name=name, ok=True, source="cli", data=data)
                output = _capture(_provider_view(snap, now), width=44)
                self._assert_no_ansi(output)

    def test_error_panel_no_ansi(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        snap = ProviderSnapshot(name="Claude", ok=False, source="cli", error="rate limited")
        output = _capture(_provider_view(snap, now), width=44)
        self._assert_no_ansi(output)

    def test_dashboard_no_ansi(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        snaps = [
            ProviderSnapshot(
                name="Codex",
                ok=True,
                source="cli",
                data={"five_hour_percent_left": 50, "weekly_percent_left": 80},
            ),
            ProviderSnapshot(name="Claude", ok=False, source="cli", error="timeout"),
        ]
        output = _capture(build_dashboard(snaps, now, 60), width=92)
        self._assert_no_ansi(output)

    def test_loading_screen_no_ansi(self) -> None:
        output = _capture(build_loading_screen("loading...", 1.5), width=80)
        self._assert_no_ansi(output)


class NarrowTerminalTests(unittest.TestCase):
    """Verify rendering doesn't crash at narrow widths."""

    def test_panel_at_minimum_width(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={"five_hour_percent_left": 50, "weekly_percent_left": 80},
        )
        output = _capture(_provider_view(snap, now), width=30)
        self.assertIn("Codex", output)

    def test_dashboard_single_column_at_narrow_width(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        snaps = [
            ProviderSnapshot(
                name="Codex",
                ok=True,
                source="cli",
                data={"five_hour_percent_left": 50},
            ),
            ProviderSnapshot(
                name="Claude",
                ok=True,
                source="cli",
                data={"session_percent_left": 30},
            ),
        ]
        # At narrow width, should still render without error
        output = _capture(build_dashboard(snaps, now, 30), width=40)
        self.assertIn("Codex", output)
        self.assertIn("Claude", output)


class HeaderStatusTests(unittest.TestCase):
    """Verify the dashboard header reports data age, never a refresh it does not run."""

    def test_header_shows_snapshot_age(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        snap = ProviderSnapshot(
            name="Codex", ok=True, source="cli", data={"five_hour_percent_left": 50}
        )
        for seconds, age in (
            (0, "just now"),
            (119, "1m ago"),
            (7200, "2h ago"),
            (172800, "2d ago"),
        ):
            with self.subTest(seconds=seconds):
                dashboard = build_dashboard([snap], now, seconds)
                output = _capture(dashboard, width=80)
                self.assertIn(f"updated 08:22 · {age}", output)
                self.assertNotIn("refresh in", output)

    def test_updating_shows_elapsed(self) -> None:
        now = datetime(2026, 3, 14, 8, 22, 30)
        snap = ProviderSnapshot(
            name="Codex", ok=True, source="cli", data={"five_hour_percent_left": 50}
        )
        dashboard = build_dashboard([snap], now, 0, updating=True, update_elapsed=3.7)
        output = _capture(dashboard, width=80)
        self.assertIn("refreshing 3.7s", output)


class AuthFixPanelTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = datetime(2026, 3, 14, 8, 22, 30)

    def test_auth_error_shows_cta_with_key(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity", ok=False, source="api", error="auth failed: run agy"
        )
        panel = _provider_view(snap, self.now, auth_fix_key="1")
        output = _capture(panel, width=60)
        self.assertIn("auth error", output)
        self.assertIn("[1]", output)
        self.assertIn("to fix", output)
        # Raw error text should NOT appear
        self.assertNotIn("run agy", output)

    def test_antigravity_retry_marker_is_neutral_and_has_no_cta(self) -> None:
        snap = ProviderSnapshot(
            name="Antigravity", ok=False, source="api", error=ANTIGRAVITY_AUTH_RETRY_MESSAGE
        )
        panel = _provider_view(snap, self.now, auth_fix_key="1")
        output = _capture(panel, width=70)
        self.assertIn("retrying", output)
        self.assertIn("values may be stale", output)
        self.assertNotIn("auth error", output)

    def test_non_auth_error_shows_raw_error(self) -> None:
        snap = ProviderSnapshot(name="Claude", ok=False, source="api", error="connection timeout")
        panel = _provider_view(snap, self.now, auth_fix_key=None)
        output = _capture(panel, width=60)
        self.assertIn("error:", output)
        self.assertIn("connection timeout", output)
        self.assertNotIn("to fix", output)

    def test_auth_fix_key_none_on_error_shows_normal_error(self) -> None:
        """When auth_fix_key is not passed, error panel is unchanged from current behavior."""
        snap = ProviderSnapshot(name="Codex", ok=False, source="api", error="HTTP 500 server error")
        panel = _provider_view(snap, self.now)
        output = _capture(panel, width=60)
        self.assertIn("error:", output)
        self.assertIn("HTTP 500 server error", output)


class AuthFixFooterTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = datetime(2026, 3, 14, 8, 22, 30)

    def test_footer_shows_fix_hints(self) -> None:
        snaps = [
            ProviderSnapshot(name="Antigravity", ok=False, source="api", error="auth failed"),
            ProviderSnapshot(
                name="Codex", ok=True, source="api", data={"five_hour_percent_left": 80}
            ),
        ]
        fix_actions = {"1": ("Antigravity", "cli", "agy")}
        dashboard = build_dashboard(snaps, self.now, 30, fix_actions=fix_actions)
        output = _capture(dashboard, width=80)
        self.assertIn("1 fix Antigravity", output)
        # Standard hints still present
        self.assertIn("q quit", output)
        self.assertIn("r refresh", output)
        self.assertIn("t History", output)

    def test_footer_multiple_fix_hints_in_order(self) -> None:
        snaps = [
            ProviderSnapshot(name="Antigravity", ok=False, source="api", error="auth failed"),
            ProviderSnapshot(name="Copilot", ok=False, source="api", error="login required"),
        ]
        fix_actions = {
            "1": ("Copilot", "cli", "gh auth login"),
            "2": ("Antigravity", "cli", "agy"),
        }
        dashboard = build_dashboard(snaps, self.now, 30, fix_actions=fix_actions)
        output = _capture(dashboard, width=100)
        self.assertIn("1 fix Copilot", output)
        self.assertIn("2 fix Antigravity", output)

    def test_footer_no_fix_hints_when_empty(self) -> None:
        snaps = [
            ProviderSnapshot(
                name="Codex", ok=True, source="api", data={"five_hour_percent_left": 80}
            ),
        ]
        dashboard = build_dashboard(snaps, self.now, 30, fix_actions={})
        output = _capture(dashboard, width=80)
        self.assertNotIn("fix", output)

    def test_footer_no_fix_hints_when_none(self) -> None:
        snaps = [
            ProviderSnapshot(
                name="Codex", ok=True, source="api", data={"five_hour_percent_left": 80}
            ),
        ]
        dashboard = build_dashboard(snaps, self.now, 30)
        output = _capture(dashboard, width=80)
        self.assertNotIn("fix", output)

    def test_auth_error_panel_gets_cta_in_dashboard(self) -> None:
        """Verify the panel inside the dashboard shows the CTA, not raw error."""
        snaps = [
            ProviderSnapshot(name="Antigravity", ok=False, source="api", error="auth failed"),
        ]
        fix_actions = {"1": ("Antigravity", "cli", "agy")}
        dashboard = build_dashboard(snaps, self.now, 30, fix_actions=fix_actions)
        output = _capture(dashboard, width=80)
        self.assertIn("auth error", output)
        self.assertIn("[1]", output)
        self.assertIn("to fix", output)
        # Raw error should not appear in the panel body
        self.assertNotIn("auth failed", output)


class PaceCharacterizationTests(unittest.TestCase):
    """Pin the exact return values of _pace_label and _billing_cycle_pace_label.

    These tests must stay green across any refactor that preserves existing
    behavior.  Do NOT change the expected literals — if they fail after a
    refactor, the refactor changed visible output.
    """

    def setUp(self) -> None:
        self.now = datetime(2026, 3, 14, 8, 22, 30)

    # ------------------------------------------------------------------
    # _pace_label — 5-hour window, reset "Resets in 2h 30m"
    # remaining_fraction = 2.5h / 5.0h = 0.50
    # ------------------------------------------------------------------

    def test_pace_label_na_when_percent_left_is_none(self) -> None:
        result = _pace_label(None, "Resets in 2h 30m", self.now, 5.0)
        self.assertEqual(result, "n/a")

    def test_pace_label_na_when_reset_text_is_none(self) -> None:
        result = _pace_label(50, None, self.now, 5.0)
        self.assertEqual(result, "n/a")

    def test_pace_label_on_pace_when_pct_matches_remaining_fraction(self) -> None:
        # 50% left, 50% of window remaining → delta=0.0 → on pace
        result = _pace_label(50, "Resets in 2h 30m", self.now, 5.0)
        self.assertEqual(result, "on pace")

    def test_pace_label_under_when_more_budget_than_time(self) -> None:
        # 60% left, 50% of window remaining → delta=+0.10 → 10% ahead
        result = _pace_label(60, "Resets in 2h 30m", self.now, 5.0)
        self.assertEqual(result, "10% ahead")

    def test_pace_label_over_when_less_budget_than_time(self) -> None:
        # 40% left, 50% of window remaining → delta=-0.10 → 10% behind
        result = _pace_label(40, "Resets in 2h 30m", self.now, 5.0)
        self.assertEqual(result, "10% behind")

    # ------------------------------------------------------------------
    # _billing_cycle_pace_label — tz-aware UTC billing cycle
    # 2026-03-01..2026-04-01, now=2026-03-14T08:22:30 → ~57% remaining
    # ------------------------------------------------------------------

    def test_billing_cycle_pace_label_on_pace_tzaware(self) -> None:
        result = _billing_cycle_pace_label(
            60,
            "2026-03-01T00:00:00+00:00",
            "2026-04-01T00:00:00+00:00",
            self.now.replace(tzinfo=timezone.utc),
        )
        self.assertEqual(result, "on pace")

    def test_billing_cycle_pace_label_under_tzaware(self) -> None:
        result = _billing_cycle_pace_label(
            70,
            "2026-03-01T00:00:00+00:00",
            "2026-04-01T00:00:00+00:00",
            self.now.replace(tzinfo=timezone.utc),
        )
        self.assertEqual(result, "13% ahead")

    def test_billing_cycle_pace_label_over_tzaware(self) -> None:
        result = _billing_cycle_pace_label(
            50,
            "2026-03-01T00:00:00+00:00",
            "2026-04-01T00:00:00+00:00",
            self.now.replace(tzinfo=timezone.utc),
        )
        self.assertEqual(result, "7% behind")

    def test_dashboard_sorts_exhausted_providers_to_bottom(self) -> None:
        """Exhausted providers are sorted after active providers in the dashboard list."""
        copilot_depleted = ProviderSnapshot(
            name="Copilot",
            ok=True,
            source="http",
            data={"premium_percent_left": 0.0, "premium_reset": "Resets Apr 01"},
        )
        codex_active = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="api",
            data={"five_hour_percent_left": 80, "weekly_percent_left": 90},
        )
        group = build_dashboard([copilot_depleted, codex_active], self.now, 120)
        output = _capture(group, width=90)
        codex_idx = output.find("Codex")
        copilot_idx = output.find("Copilot")
        self.assertNotEqual(codex_idx, -1)
        self.assertNotEqual(copilot_idx, -1)
        self.assertLess(codex_idx, copilot_idx)

    def _mistral(self, name: str, usage: float | None, ok: bool = True) -> ProviderSnapshot:
        if not ok:
            return ProviderSnapshot(name=name, ok=False, source="api", error="boom")
        return ProviderSnapshot(
            name=name,
            ok=True,
            source="api",
            data={
                "usage_percent": usage,
                "reset_at": "Resets Oct 01 at 12:00 AM",
                "start_date": "2026-09-01T00:00:00+00:00",
                "end_date": "2026-10-01T00:00:00+00:00",
            },
        )

    def test_mistral_entries_render_as_one_card_with_two_bars(self) -> None:
        output = _capture(
            build_dashboard(
                [self._mistral("Vibe", 20.0), self._mistral("Vibe Code", 60.0)], self.now, 30
            ),
            width=100,
        )
        self.assertEqual(output.count("Mistral"), 1)
        self.assertNotIn("Vibe Code", output)
        self.assertIn("API", output)
        self.assertIn("80%", output)
        self.assertIn("40%", output)

    def test_exhausted_api_allowance_keeps_the_card_active_for_vibe(self) -> None:
        output = _capture(
            build_dashboard(
                [self._mistral("Vibe", 100.0), self._mistral("Vibe Code", 60.0)], self.now, 30
            ),
            width=100,
        )
        self.assertNotIn("empty", output)
        self.assertIn("40%", output)

    def test_both_allowances_exhausted_is_a_depleted_mistral_card(self) -> None:
        output = _capture(
            build_dashboard(
                [self._mistral("Vibe", 100.0), self._mistral("Vibe Code", 100.0)], self.now, 30
            ),
            width=100,
        )
        self.assertIn("Mistral !", output)
        self.assertIn("0.0%", output)
        self.assertIn("empty", output)
        self.assertIn("Oct 01", output)

    def test_one_failed_allowance_shows_only_the_other_bar(self) -> None:
        merged = merge_mistral_snapshots(
            [self._mistral("Vibe", None, ok=False), self._mistral("Vibe Code", 60.0)]
        )
        (card,) = merged
        self.assertTrue(card.ok)
        self.assertIn("vibe_usage_percent", card.data)
        self.assertNotIn("api_usage_percent", card.data)

    def test_both_failed_allowances_merge_to_one_error_card(self) -> None:
        (card,) = merge_mistral_snapshots(
            [self._mistral("Vibe", None, ok=False), self._mistral("Vibe Code", None, ok=False)]
        )
        self.assertFalse(card.ok)
        self.assertEqual(card.name, "Mistral")

    def test_merge_leaves_other_providers_and_position_alone(self) -> None:
        codex = ProviderSnapshot(name="Codex", ok=True, source="cli", data={})
        merged = merge_mistral_snapshots(
            [codex, self._mistral("Vibe", 1.0), self._mistral("Vibe Code", 2.0)]
        )
        self.assertEqual([snap.name for snap in merged], ["Codex", "Mistral"])

    def test_billing_cycle_pace_label_on_pace_naive(self) -> None:
        result = _billing_cycle_pace_label(30, "2026-03-01", "2026-03-20", self.now)
        self.assertEqual(result, "on pace")

    def test_billing_cycle_pace_label_under_naive(self) -> None:
        result = _billing_cycle_pace_label(35, "2026-03-01", "2026-03-20", self.now)
        self.assertEqual(result, "5% ahead")

    def test_billing_cycle_pace_label_over_naive(self) -> None:
        result = _billing_cycle_pace_label(20, "2026-03-01", "2026-03-20", self.now)
        self.assertEqual(result, "10% behind")


class ProviderCreditHelpersTests(unittest.TestCase):
    def test_codex_credits_text(self) -> None:
        self.assertEqual(_codex_credits_text(125), "125")
        self.assertEqual(_codex_credits_text(2500), "2,500")
        self.assertEqual(_codex_credits_text(10000), "10,000")
        self.assertEqual(_codex_credits_text(125.5), "125.5")
        self.assertEqual(_codex_credits_text(125.25), "125.25")
        self.assertEqual(_codex_credits_text(100.004), "100.0")
        self.assertEqual(_codex_credits_text(0), "0")
        self.assertIsNone(_codex_credits_text(-10))
        self.assertIsNone(_codex_credits_text(float("nan")))
        self.assertIsNone(_codex_credits_text(float("inf")))
        self.assertIsNone(_codex_credits_text(None))
        self.assertIsNone(_codex_credits_text(True))
        self.assertIsNone(_codex_credits_text(False))
        self.assertIsNone(_codex_credits_text("100"))

    def test_dollar_credit_text(self) -> None:
        self.assertEqual(_dollar_credit_text(87.75), "$87.75")
        self.assertEqual(_dollar_credit_text(5), "$5.00")
        self.assertEqual(_dollar_credit_text(0), "$0.00")
        self.assertIsNone(_dollar_credit_text(-5))
        self.assertIsNone(_dollar_credit_text(float("nan")))
        self.assertIsNone(_dollar_credit_text(float("inf")))
        self.assertIsNone(_dollar_credit_text(None))
        self.assertIsNone(_dollar_credit_text(True))
        self.assertIsNone(_dollar_credit_text(False))
        self.assertIsNone(_dollar_credit_text("5.00"))

    def test_zen_credit_text(self) -> None:
        self.assertEqual(_zen_credit_text(12.345), "$12.345")
        self.assertEqual(_zen_credit_text(0), "$0.000")
        self.assertIsNone(_zen_credit_text(-0.001))
        self.assertIsNone(_zen_credit_text(float("nan")))
        self.assertIsNone(_zen_credit_text(None))
        self.assertIsNone(_zen_credit_text(True))
        self.assertIsNone(_zen_credit_text(False))

    def test_provider_credit_entry(self) -> None:
        self.assertEqual(
            _provider_credit_entry("OpenCode Go", {"zen_credit": 12.345}),
            ("Zen credit", "$12.345"),
        )
        self.assertEqual(
            _provider_credit_entry("Codex", {"credits": 2500}),
            ("Credits", "2,500"),
        )
        self.assertEqual(
            _provider_credit_entry("Claude", {"credit_balance": 87.75}),
            ("Credit", "$87.75"),
        )
        self.assertIsNone(_provider_credit_entry("Codex", {"zen_credit": 12.345}))
        self.assertIsNone(_provider_credit_entry("Claude", {"credits": 500}))
        self.assertIsNone(_provider_credit_entry("OpenCode Go", {"credits": 500}))
        self.assertIsNone(_provider_credit_entry("Vibe", {"credit_balance": 10.0}))
        self.assertIsNone(_provider_credit_entry("Copilot", {"credit_balance": 10.0}))
        self.assertIsNone(_provider_credit_entry("Antigravity", {"credits": 100}))
        self.assertIsNone(_provider_credit_entry("Unknown", {"credits": 100}))
