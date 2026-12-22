"""Aligned single-list Now dashboard tests."""

from __future__ import annotations

import re
import unittest
from datetime import datetime, timedelta
from io import StringIO

from rich.console import Console
from rich.live import Live

from gradus.now_view import build_dashboard
from gradus.providers import ProviderSnapshot
from gradus.snapshot import ANTIGRAVITY_AUTH_RETRY_MESSAGE
from gradus.ui import ACCENT_STYLES, THEME, _percent_str

NOW = datetime(2026, 3, 14, 8, 22, 30)


def _capture(renderable, *, width: int = 100) -> str:
    """Render plain text at width without ANSI escapes."""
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


def _capture_colored(renderable, *, width: int = 100) -> str:
    """Render with ANSI colour preserved."""
    console = Console(
        file=StringIO(),
        theme=THEME,
        force_terminal=True,
        color_system="256",
        width=width,
        _environ={"TERM": "xterm-256color"},
    )
    console.print(renderable)
    return console.file.getvalue()


def _render_lines(renderable, *, width: int, height: int) -> list[str]:
    """Render with a known ConsoleOptions.height and return plain lines."""
    console = Console(
        file=StringIO(),
        theme=THEME,
        force_terminal=False,
        width=width,
        no_color=True,
        _environ={"TERM": "xterm-256color"},
    )
    options = console.options.update_height(height)
    rows = console.render_lines(renderable, options, pad=False)
    return ["".join(segment.text for segment in row).rstrip() for row in rows]


def _codex(percent: float = 68, reset: str = "Resets 1:16 PM (EDT)") -> ProviderSnapshot:
    return ProviderSnapshot(
        name="Codex",
        ok=True,
        source="cli",
        data={
            "five_hour_percent_left": percent,
            "five_hour_reset": reset,
            "weekly_percent_left": 91,
            "weekly_reset": "Resets Mar 17 at 9 PM",
        },
    )


def _claude() -> ProviderSnapshot:
    return ProviderSnapshot(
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


def _bar_start(line: str) -> int:
    """Return the first bar cell column in a line."""
    glyphs = ("▓", "█", "░", "·")
    positions = [line.index(glyph) for glyph in glyphs if glyph in line]
    return min(positions)


class NowListLayoutTests(unittest.TestCase):
    def test_columns_align_across_providers_and_rows(self) -> None:
        output = _capture(build_dashboard([_codex(), _claude()], NOW, 30), width=100)
        lines = [line for line in output.splitlines() if re.search(r"\b(5h|1w)\b", line)]
        self.assertEqual(len(lines), 4)
        self.assertEqual(len({_bar_start(line) for line in lines}), 1)
        reset_starts = {
            line.index(match.group(0))
            for line in lines
            for match in [re.search(r"(13:16|Mar 17 \d\d:00)", line)]
            if match
        }
        self.assertEqual(len(reset_starts), 1)
        self.assertTrue(all(line.startswith("│ ") and line.endswith(" │") for line in lines))

    def test_each_provider_has_its_own_titled_border(self) -> None:
        lines = _capture(build_dashboard([_codex(), _claude()], NOW, 0), width=100).splitlines()
        self.assertEqual(sum(line.startswith("╭─ ") for line in lines), 2)
        self.assertEqual(sum(line.startswith("╰─") for line in lines), 2)
        self.assertEqual(sum("Codex" in line for line in lines), 1)

    def test_border_colour_follows_provider_state(self) -> None:
        cached = ProviderSnapshot(
            name="Codex", ok=True, source="cli", data=_codex().data, cached_since=NOW
        )
        failed = ProviderSnapshot(name="Codex", ok=False, source="cli", error="boom")
        for snap, style in (
            (_codex(), "accent.codex"),
            (cached, "text.yellow"),
            (failed, "text.red"),
        ):
            with self.subTest(style=style):
                colored = _capture_colored(build_dashboard([snap], NOW, 0), width=100)
                self.assertIn(f"\x1b[38;5;{THEME.styles[style].color.number}m╭─", colored)

    def test_width_sweep_never_overflows(self) -> None:
        snaps = [
            _codex(),
            _claude(),
            ProviderSnapshot(
                name="Antigravity",
                ok=True,
                source="cli",
                data={
                    "five_hour_percent_left": 86,
                    "five_hour_reset": "resets in 3h 19m",
                    "weekly_percent_left": 96,
                    "weekly_reset": "resets in 5d 18h",
                    "third_party_five_hour_percent_left": 55,
                    "third_party_five_hour_reset": "Resets 9:22 AM",
                    "third_party_weekly_percent_left": 72,
                    "third_party_weekly_reset": "Resets Mar 21 at 8:22 AM",
                },
            ),
            ProviderSnapshot(
                name="Custom",
                ok=True,
                source="script",
                data={"account": "team", "remaining": "unknown"},
            ),
            ProviderSnapshot(name="Claude [HTTP]", ok=False, source="api", error="x" * 90),
            ProviderSnapshot(
                name="Copilot",
                ok=True,
                source="http",
                data={"premium_percent_left": 0.0, "premium_reset": "Resets Apr 01"},
            ),
        ]
        for width in (32, 47, 48, 78, 79, 100, 160):
            with self.subTest(width=width):
                output = _capture(build_dashboard(snaps, NOW, 30), width=width)
                self.assertTrue(all(len(line) <= width for line in output.splitlines()))

    def test_bar_and_reset_columns_follow_width_rules(self) -> None:
        narrow = _capture(build_dashboard([_codex()], NOW, 30), width=68)
        self.assertNotIn("▓", narrow)
        self.assertNotIn("░", narrow)
        self.assertIn("Mar 17 21:00", narrow)
        self.assertIn("▓", _capture(build_dashboard([_codex()], NOW, 30), width=69))
        self.assertIn("Mar 17 21:00", _capture(build_dashboard([_codex()], NOW, 30), width=44))
        output_43 = _capture(build_dashboard([_codex()], NOW, 30), width=43)
        self.assertNotIn("Mar 17", output_43)
        self.assertIn("30% behind", output_43)
        self.assertIn("41% ahead", output_43)

    def test_short_windows_tighten_then_name_what_is_hidden(self) -> None:
        def body(height: int) -> str:
            lines = _render_lines(
                build_dashboard([_codex(), _claude()], NOW, 0), width=100, height=height
            )
            self.assertLessEqual(len(lines), height)
            self.assertIn("q quit", " ".join(lines))
            return "\n".join(lines)

        self.assertEqual(body(12).count("╭"), 2)
        for height in (11, 10, 9):
            with self.subTest(height=height):
                self.assertEqual(body(height).count("╭"), 1)
                self.assertIn("├─ Claude", body(height))
        self.assertNotIn("╭", body(8))
        self.assertNotIn("too short", body(6))
        cut = body(5)
        self.assertIn("Window too short for: Claude", cut)
        self.assertIn("Codex", cut)


class NowListBehaviorTests(unittest.TestCase):
    def test_number_logic_truncation_and_omit_when_empty(self) -> None:
        snap = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 47.8,
                "five_hour_reset": "Resets 1:16 PM",
                "weekly_percent_left": 9.1,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(build_dashboard([snap], NOW, 30), width=100)
        self.assertIn("47%", output)
        self.assertIn(f"{_percent_str(9.1)}%", output)
        absent_5h = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": None,
                "weekly_percent_left": 91,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        output = _capture(build_dashboard([absent_5h], NOW, 30), width=100)
        self.assertNotRegex(output, r"\b5h\b")
        self.assertIn("1w", output)

    def test_fable_display_only_row_and_antigravity_cg_validity(self) -> None:
        claude = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={
                "weekly_percent_left": 42,
                "fable_percent_left": 0,
                "fable_reset": "Resets 9 PM",
            },
        )
        output = _capture(build_dashboard([claude], NOW, 30), width=100)
        self.assertIn("Fab", output)
        self.assertIn(f"{_percent_str(0)}%", output)
        antigravity = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 86,
                "five_hour_reset": "resets in 3h 19m",
                "weekly_percent_left": 96,
                "weekly_reset": "resets in 5d 18h",
                "third_party_five_hour_percent_left": 55,
                "third_party_five_hour_reset": "Resets 9:22 AM",
                "third_party_weekly_percent_left": "bad",
            },
        )
        output = _capture(build_dashboard([antigravity], NOW, 30), width=100)
        self.assertIn("cg5", output)
        self.assertNotIn("cg1w", output)

    def test_mistral_merge_and_credits(self) -> None:
        vibe = ProviderSnapshot(
            name="Vibe",
            ok=True,
            source="api",
            data={
                "usage_percent": 20.0,
                "reset_at": "Resets Oct 01 at 12:00 AM",
                "start_date": "2026-09-01T00:00:00+00:00",
                "end_date": "2026-10-01T00:00:00+00:00",
            },
        )
        vibe_code = ProviderSnapshot(
            name="Vibe Code",
            ok=True,
            source="api",
            data={
                "usage_percent": 60.0,
                "reset_at": "Resets Oct 01 at 12:00 AM",
                "start_date": "2026-09-01T00:00:00+00:00",
                "end_date": "2026-10-01T00:00:00+00:00",
            },
        )
        opencode = ProviderSnapshot(
            name="OpenCode Go",
            ok=True,
            source="api",
            data={"weekly_percent_left": 90, "zen_credit": 12.345},
        )
        codex = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={"weekly_percent_left": 90, "credits": 2500},
        )
        claude = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={"weekly_percent_left": 90, "credit_balance": 87.75},
        )
        output = _capture(
            build_dashboard([vibe, vibe_code, opencode, codex, claude], NOW, 30), width=100
        )
        self.assertEqual(output.count("Mistral"), 1)
        self.assertIn("API", output)
        self.assertIn("Vibe", output)
        self.assertIn("80%", output)
        self.assertIn("40%", output)
        self.assertIn("Zen credit", output)
        self.assertIn("$12.345", output)
        self.assertIn("Credits", output)
        self.assertIn("2,500", output)
        self.assertIn("Credit", output)
        self.assertIn("$87.75", output)
        self.assertTrue(output.count("Credit") >= 2)

    def test_copilot_month_logic(self) -> None:
        snap = ProviderSnapshot(
            name="Copilot",
            ok=True,
            source="cli",
            data={"premium_percent_left": 97.6, "premium_reset": "Resets Apr 01 12:00 AM"},
        )
        output = _capture(build_dashboard([snap], NOW, 30), width=100)
        self.assertIn("mo", output)
        self.assertIn("97%", output)
        self.assertIn("Apr 01", output)
        self.assertTrue(any(word in output for word in ("ahead", "behind", "on pace")))

    def test_errors_stay_inline_and_wrap_at_60_columns(self) -> None:
        message = "connection timeout while contacting upstream provider gateway " * 2
        snap = ProviderSnapshot(name="Claude", ok=False, source="cli", error=message)
        output = _capture(build_dashboard([snap], NOW, 30), width=60)
        lines = output.splitlines()
        self.assertIn("Claude", lines[2])
        self.assertIn("error:", lines[3])
        self.assertTrue(all(len(line) <= 60 for line in lines))
        joined = " ".join(line.strip("│ ") for line in lines[3:-3])
        self.assertIn(f"error: {message.strip()}", joined)
        self.assertNotIn("▓", output)

    def test_error_wording_variants(self) -> None:
        retry = ProviderSnapshot(
            name="Antigravity", ok=False, source="api", error=ANTIGRAVITY_AUTH_RETRY_MESSAGE
        )
        stale = ProviderSnapshot(
            name="Claude", ok=False, source="api", error="stale — offline for 7m"
        )
        auth = ProviderSnapshot(name="Copilot", ok=False, source="api", error="auth failed")
        output_retry = _capture(build_dashboard([retry], NOW, 30), width=70)
        self.assertIn("retrying — values may be stale", output_retry)
        output_stale = _capture(build_dashboard([stale], NOW, 30), width=70)
        self.assertIn("stale — offline for 7m", output_stale)
        self.assertNotIn("error:", output_stale)
        output_auth = _capture(
            build_dashboard(
                [auth], NOW, 30, fix_actions={"1": ("Copilot", "cli", "gh auth login")}
            ),
            width=70,
        )
        self.assertIn("auth error — press [1] to fix", output_auth)
        self.assertNotIn("auth failed", output_auth)

    def test_badges_sit_inside_the_card(self) -> None:
        codex = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli (cached)",
            data=_codex().data,
            cached_since=NOW - timedelta(minutes=3),
        )
        claude = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="snapshot (cached)",
            data=_claude().data,
            error="HTTP 429",
            cached_since=NOW - timedelta(minutes=14),
        )
        antigravity = ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="snapshot (cached)",
            data={"five_hour_percent_left": 62.0, "five_hour_reset": "Resets 9:22 AM"},
            error=ANTIGRAVITY_AUTH_RETRY_MESSAGE,
            cached_since=NOW - timedelta(minutes=14),
        )
        output = _capture(build_dashboard([codex, claude, antigravity], NOW, 30), width=100)
        self.assertIn("offline 3m", output)
        self.assertIn("rate limited; cached 14m", output)
        self.assertIn("retrying; cached 14m", output)
        self.assertIn("│ offline 3m", output)
        self.assertIn("│ rate limited; cached 14m", output)
        cached_only = ProviderSnapshot(
            name="Codex", ok=True, source="snapshot (cached)", data=_codex().data
        )
        self.assertIn("live", _capture(build_dashboard([cached_only], NOW, 30), width=100))

    def test_warning_provider_gets_red_bang(self) -> None:
        warning = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={"five_hour_percent_left": 20, "five_hour_reset": "Resets in 4h 0m"},
        )
        healthy = ProviderSnapshot(
            name="Claude",
            ok=True,
            source="cli",
            data={"session_percent_left": 96, "primary_reset": "Resets in 10m"},
        )
        output = _capture(build_dashboard([warning, healthy], NOW, 30), width=100)
        self.assertIn("Codex !", output)
        self.assertIn("Claude ", output)
        self.assertNotIn("Claude !", output)
        colored = _capture_colored(build_dashboard([warning], NOW, 30), width=100)
        red = THEME.styles["text.red"].color.number
        self.assertRegex(colored, rf"\x1b\[1;38;5;{red}m !\x1b\[0m")

    def test_exhausted_rows_last_with_empty_bar_and_blocked_pool(self) -> None:
        exhausted = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="cli",
            data={
                "five_hour_percent_left": 0.0,
                "five_hour_reset": "Resets 1:16 PM",
                "weekly_percent_left": 88,
                "weekly_reset": "Resets Mar 17 at 9 PM",
            },
        )
        active = _claude()
        output = _capture(build_dashboard([exhausted, active], NOW, 30), width=100)
        self.assertLess(output.index("Claude"), output.index("Codex"))
        self.assertIn("0.0%", output)
        self.assertIn("empty", output)
        self.assertIn("blocked", output)
        self.assertIn("░", output)
        codex_lines = [line for line in output.splitlines() if "empty" in line or "blocked" in line]
        self.assertEqual(len(codex_lines), 2)
        self.assertTrue(all("▓" not in line for line in codex_lines))
        self.assertIn("13:16", codex_lines[0])
        self.assertIn("13:16", codex_lines[1])
        self.assertNotIn("Mar 17 21:00", output)
        for width in (48, 60, 78):
            with self.subTest(width=width):
                narrow = _capture(build_dashboard([exhausted], NOW, 30), width=width)
                self.assertIn("0.0%", narrow)
                self.assertIn("empty", narrow)

    def test_exhausted_antigravity_pool_resets_scoped(self) -> None:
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
        output = _capture(build_dashboard([snap], NOW, 30), width=100)
        labels = ("5h", "1w", "cg5", "cg1w")
        lines = {
            label: line
            for line in output.splitlines()
            for label in labels
            if re.search(rf"\b{label}\b", line)
        }
        self.assertIn("10:00", lines["1w"])
        self.assertNotIn("12:00", lines["1w"])
        self.assertIn("12:00", lines["cg5"])
        self.assertNotIn("10:00", lines["cg5"])
        self.assertIn("blocked", lines["1w"])
        self.assertIn("empty", lines["5h"])

    def test_generic_unknown_provider_keeps_key_value_lines(self) -> None:
        snap = ProviderSnapshot(
            name="Custom",
            ok=True,
            source="script",
            data={"account": "team", "remaining": "unknown"},
        )
        output = _capture(build_dashboard([snap], NOW, 30), width=100)
        self.assertIn("Custom", output)
        self.assertIn("status ok", output)
        self.assertIn("source script", output)
        self.assertIn("account team", output)
        self.assertIn("remaining unknown", output)
        self.assertNotIn("▓", output)

    def test_header_and_footer_keys(self) -> None:
        fix = {"1": ("Claude", "cli", "claude auth login")}
        output = _capture(
            build_dashboard([_codex()], NOW, 57, fix_actions=fix, sort_option="urgent"),
            width=100,
        )
        header = output.splitlines()[0]
        self.assertIn("updated 08:22 · just now", header)
        footer = output.splitlines()[-1]
        self.assertIn("s sort: Most urgent", footer)
        self.assertIn("r refresh", footer)
        self.assertIn("t History", footer)
        self.assertIn("q quit", footer)
        self.assertIn("1 fix Claude", footer)
        self.assertLess(footer.index("s sort:"), footer.index("r refresh"))
        self.assertLess(footer.index("r refresh"), footer.index("t History"))
        self.assertLess(footer.index("t History"), footer.index("q quit"))
        narrow = _capture(build_dashboard([_codex()], NOW, 57), width=60)
        self.assertIn("08:22 · just now", narrow.splitlines()[0])
        updating = _capture(
            build_dashboard([_codex()], NOW, 0, updating=True, update_elapsed=1.2), width=100
        )
        self.assertIn("refreshing 1.2s", updating.splitlines()[0])
        self.assertNotIn("updated", updating.splitlines()[0])

    def test_failed_refresh_is_reported_with_data_age(self) -> None:
        dashboard = build_dashboard([_codex()], NOW, 300, refresh_failed=True)
        self.assertIn("refresh failed · 08:22 · 5m ago", _capture(dashboard, width=100))
        self.assertIn("refresh failed", _capture(dashboard, width=50).splitlines()[0])

    def test_live_screen_fits_a_short_terminal(self) -> None:
        console = Console(file=StringIO(), theme=THEME, force_terminal=True, width=80, height=9)
        dashboard = build_dashboard([_codex(), _claude()], NOW, 0, height=9)
        with Live(dashboard, console=console, screen=True, auto_refresh=False) as live:
            rows = console.render_lines(live.get_renderable(), console.options, pad=False)
            screen = "".join(segment.text for row in rows for segment in row)
            live.refresh()
        self.assertIn("├─ Claude", screen)
        self.assertIn("q quit", re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", console.file.getvalue()))

    def test_cached_provider_shows_one_age(self) -> None:
        cached = ProviderSnapshot(
            name="Codex",
            ok=True,
            source="snapshot (cached)",
            data=_codex().data,
            cached_since=NOW - timedelta(minutes=7),
        )
        output = _capture(build_dashboard([cached], NOW, 0), width=100)
        self.assertIn("offline 7m", output)
        self.assertNotIn("cached 7m", output)

    def test_narrow_footer_keeps_quit(self) -> None:
        output = _capture(build_dashboard([_codex()], NOW, 57, sort_option="urgent"), width=40)
        self.assertIn("q quit", output.splitlines()[-1])

    def test_colour_render_keeps_bold_theme_colour_and_does_not_leak(self) -> None:
        colored = _capture_colored(build_dashboard([_codex()], NOW, 30), width=100)
        codex_color = THEME.styles["accent.codex"].color.number
        red = THEME.styles["bar.red"].color.number
        muted = THEME.styles["text.muted"].color.number
        self.assertIn(f"\x1b[1;38;5;{codex_color}mCodex\x1b[0m", colored)
        self.assertRegex(colored, rf"\x1b\[1;38;5;{red}m\s*68% ")
        self.assertIn(f"\x1b[38;5;{muted}m5h", colored)
        self.assertNotIn(f"\x1b[1;38;5;{muted}m5h", colored)
        self.assertEqual(ACCENT_STYLES["Antigravity"], "accent.gemini")

    def test_error_and_exhausted_colours(self) -> None:
        red = THEME.styles["text.red"].color.number
        yellow = THEME.styles["text.yellow"].color.number
        stale = ProviderSnapshot(
            name="Claude", ok=False, source="api", error="stale — offline for 7m"
        )
        stale_colored = _capture_colored(build_dashboard([stale], NOW, 30), width=100)
        self.assertRegex(stale_colored, rf"38;5;{yellow}m[^\x1b]*stale")
        exhausted = ProviderSnapshot(
            name="Copilot",
            ok=True,
            source="http",
            data={"premium_percent_left": 0.0, "premium_reset": "Resets Apr 01"},
        )
        exhausted_colored = _capture_colored(build_dashboard([exhausted], NOW, 30), width=100)
        self.assertRegex(exhausted_colored, rf"38;5;{red}m[^\x1b]*empty")
        self.assertRegex(exhausted_colored, rf"38;5;{red}m[^\x1b]*Apr 01")


if __name__ == "__main__":
    unittest.main()
