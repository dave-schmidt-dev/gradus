"""Aligned single-list Now dashboard rendering."""

from __future__ import annotations

import textwrap
from dataclasses import dataclass
from datetime import datetime

from rich.console import Console, ConsoleOptions, Group, RenderableType, RenderResult
from rich.style import Style
from rich.text import Text

from . import ui
from .providers import ProviderSnapshot
from .snapshot import is_antigravity_auth_retry, warning_window_ids
from .tui_chrome import build_footer, build_header

_NAME_WIDTH = 14
_LABEL_WIDTH = 6
_PERCENT_WIDTH = 6
_PACE_WIDTH = 13
_RESET_WIDTH = 14
_RESET_GAP = 2
_BAR_MIN_WIDTH = 79
_RESET_MIN_WIDTH = 48
_FIXED_BAR_COLUMNS = (
    _NAME_WIDTH + _LABEL_WIDTH + _PERCENT_WIDTH + _RESET_GAP + _RESET_WIDTH + _PACE_WIDTH
)
_BAR_CONSOLE = Console(theme=ui.THEME, width=300)


@dataclass(frozen=True, slots=True)
class _Section:
    """One provider's prepared rows and indented metadata for the list."""

    name: str
    warning: bool
    generic: bool
    rows: tuple[
        tuple[RenderableType, RenderableType, RenderableType, RenderableType, RenderableType], ...
    ]
    credits: tuple[str, str] | None
    badges: tuple[tuple[str, str], ...]
    error: tuple[str, str] | None


def _resolve_style(style: str | Style | None) -> Style:
    """Resolve a theme style name or Style into a concrete Style object."""
    if isinstance(style, Style):
        return style
    if not style:
        return Style()
    if style in ui.THEME.styles:
        return ui.THEME.styles[style]
    return Style.parse(style)


def _bold(style: str | Style | None) -> Style:
    """Compose a bold style while preserving a theme style's colour."""
    return Style(bold=True) + _resolve_style(style)


def _cell_plain(cell: RenderableType) -> str:
    """Return the plain text for a Text cell, or an empty string otherwise."""
    return cell.plain if isinstance(cell, Text) else ""


def _cell_style(cell: RenderableType) -> str | Style | None:
    """Return a Text cell's base style, if any."""
    return cell.style if isinstance(cell, Text) else None


def _clip(text: str, width: int) -> str:
    """Clip plain text to width, marking truncation when there is room."""
    if width <= 0:
        return ""
    if len(text) <= width:
        return text
    if width == 1:
        return text[:1]
    return text[: width - 1] + "…"


def _pad_clip(text: str, width: int) -> str:
    """Clip text to width and pad it with spaces to fill the column."""
    fitted = _clip(text, width)
    return fitted + " " * max(0, width - len(fitted))


def _append_name(line: Text, name: str, warning: bool, width: int, accent: str) -> None:
    """Append the provider name cell, including its optional red warning mark."""
    if width <= 0:
        return
    if warning:
        available = max(0, width - 2)
        shown = _clip(name, available)
        line.append(shown, style=_bold(accent))
        if width >= 2:
            line.append(" !", style=_bold("text.red"))
        line.append(" " * max(0, width - len(shown) - 2))
        return
    shown = _clip(name, width)
    line.append(shown, style=_bold(accent))
    line.append(" " * max(0, width - len(shown)))


def _badges(snapshot: ProviderSnapshot, name: str, now: datetime) -> tuple[tuple[str, str], ...]:
    """Return indented status badges for a cached/offline provider."""
    badges: list[tuple[str, str]] = []
    if snapshot.ok and snapshot.cached_since:
        age_sec = max(0, int((now - snapshot.cached_since).total_seconds()))
        if age_sec < 60:
            age_str = "<1m"
        elif age_sec < 3600:
            age_str = f"{age_sec // 60}m"
        else:
            age_str = f"{age_sec // 3600}h"
        error = (snapshot.error or "").lower()
        if is_antigravity_auth_retry(snapshot.error):
            text = f"retrying; cached {age_str}"
        elif name == "Claude" and (
            "http 429" in error or "rate limited" in error or "rate-limit" in error
        ):
            text = f"rate limited; cached {age_str}"
        else:
            text = f"offline {age_str}"
        badges.append((text, "text.yellow"))
    cached_badge = (
        ui._cached_badge_text(snapshot, now) if "cached" in snapshot.source.lower() else None
    )
    if cached_badge:
        badges.append((cached_badge, ui.ACCENT_STYLES.get(name, "accent.gemini")))
    return tuple(badges)


def _error_message(snapshot: ProviderSnapshot, auth_fix_key: str | None) -> tuple[str, str]:
    """Return the inline error wording and style for a failed snapshot."""
    if is_antigravity_auth_retry(snapshot.error):
        return "retrying — values may be stale", "text.yellow"
    if snapshot.error and snapshot.error.startswith("stale"):
        return snapshot.error, "text.yellow"
    if auth_fix_key is not None:
        return f"auth error — press [{auth_fix_key}] to fix", "text.red"
    message = ui._truncate(snapshot.error or "unknown error", 60)
    return f"error: {message}", "text.red"


def _collect_rows(snapshot: ProviderSnapshot, now: datetime) -> tuple[ui.RowCollector, bool]:
    """Collect one snapshot's rows through the shared ui row builders."""
    collector = ui.RowCollector()
    name = snapshot.name.removesuffix(" [HTTP]")
    generic = False
    if not snapshot.ok or snapshot.data is None:
        return collector, generic
    spec = ui.PROVIDER_RENDER_SPECS.get(name)
    if ui._provider_is_empty(snapshot, now):
        ui._add_empty_view(collector, snapshot, now)
    elif name == "Copilot":
        ui._add_copilot_rows(collector, snapshot.data, now)
    elif spec is None and name not in {ui.MISTRAL_NAME, *ui.MISTRAL_ENTRY_NAMES}:
        generic = True
        ui._add_generic_rows(collector, snapshot.data, snapshot.source)
    elif name == ui.MISTRAL_NAME:
        ui._add_mistral_rows(collector, snapshot.data, now)
    elif name in ui.MISTRAL_ENTRY_NAMES:
        ui._add_vibe_rows(collector, snapshot.data, now)
    elif name == "Antigravity":
        ui._add_antigravity_rows(collector, snapshot.data, now, spec.windows if spec else ())
    elif spec:
        ui._add_usage_rows(collector, snapshot.data, now, spec.windows)
    return collector, generic


def _prepare_sections(
    snapshots: list[ProviderSnapshot],
    now: datetime,
    sort_option: str,
    fix_actions: dict[str, tuple[str, str, str]] | None,
) -> list[_Section]:
    """Prepare ordered provider sections with rows, errors, credits, and badges."""
    active_snaps = [s for s in snapshots if not ui._provider_is_empty(s, now)]
    exhausted_snaps = [s for s in snapshots if ui._provider_is_empty(s, now)]
    ordered = ui._sort_provider_partition(active_snaps, now, sort_option) + (
        ui._sort_provider_partition(exhausted_snaps, now, sort_option)
    )

    fix_key_by_name: dict[str, str] = {}
    if fix_actions:
        for key, (name, _, _) in fix_actions.items():
            fix_key_by_name[name] = key
        fix_key_by_name[ui.MISTRAL_NAME] = fix_key_by_name.get("Vibe") or fix_key_by_name.get(
            "Vibe Code", ""
        )
        if not fix_key_by_name[ui.MISTRAL_NAME]:
            del fix_key_by_name[ui.MISTRAL_NAME]

    sections: list[_Section] = []
    for snapshot in ordered:
        name = snapshot.name.removesuffix(" [HTTP]")
        warning = bool(warning_window_ids(snapshot, now)) if snapshot.ok else False
        if not snapshot.ok:
            auth_fix_key = fix_key_by_name.get(name) or fix_key_by_name.get(snapshot.name)
            error = _error_message(snapshot, auth_fix_key)
            sections.append(_Section(name, warning, False, (), None, (), error))
            continue
        collector, generic = _collect_rows(snapshot, now)
        credit = ui._provider_credit_entry(name, snapshot.data)
        sections.append(
            _Section(
                name=name,
                warning=warning,
                generic=generic,
                rows=tuple(collector.rows),
                credits=credit,
                badges=_badges(snapshot, name, now),
                error=None,
            )
        )
    return sections


def _append_bar(line: Text, bar: RenderableType, width: int) -> None:
    """Append a usage bar rendered to exactly width cells."""
    if width <= 0:
        return
    options = _BAR_CONSOLE.options.update(width=width)
    for segment in _BAR_CONSOLE.render(bar, options):
        if segment.text != "\n":
            line.append(segment.text, style=segment.style)


def _column_layout(width: int) -> tuple[int, int, int, bool, bool]:
    """Return name width, bar width, reset width, and inclusion flags for width."""
    include_bar = width >= _BAR_MIN_WIDTH
    include_reset = width >= _RESET_MIN_WIDTH
    if not include_reset:
        name_width = min(_NAME_WIDTH, max(0, width - (_LABEL_WIDTH + _PERCENT_WIDTH + _PACE_WIDTH)))
        return name_width, 0, 0, include_bar, False
    bar_width = width - _FIXED_BAR_COLUMNS if include_bar else 0
    reset_width = (
        _RESET_WIDTH
        if include_bar
        else min(
            _RESET_WIDTH,
            max(
                0, width - (_NAME_WIDTH + _LABEL_WIDTH + _PERCENT_WIDTH + _PACE_WIDTH + _RESET_GAP)
            ),
        )
    )
    return _NAME_WIDTH, bar_width, reset_width, include_bar, True


def _render_generic(section: _Section, width: int, name_width: int) -> list[Text]:
    """Render an unknown provider's generic key/value lines."""
    lines: list[Text] = []
    accent = ui.ACCENT_STYLES.get(section.name, "accent.gemini")
    for index, (label_cell, value_cell, *_unused) in enumerate(section.rows):
        line = Text(no_wrap=True)
        if index == 0:
            _append_name(line, section.name, section.warning, name_width, accent)
        else:
            line.append(" " * name_width)
        line.append(_cell_plain(label_cell), style=_resolve_style(_cell_style(label_cell)))
        line.append(" ")
        line.append(_cell_plain(value_cell), style=_resolve_style(_cell_style(value_cell)))
        if len(line.plain) > width:
            line.truncate(width)
        lines.append(line)
    return lines


def _render_section(section: _Section, width: int) -> list[Text]:
    """Render one provider's rows and indented metadata at width."""
    name_width, bar_width, reset_width, include_bar, include_reset = _column_layout(width)
    if section.error is not None:
        error_text, error_style = section.error
        accent = ui.ACCENT_STYLES.get(section.name, "accent.gemini")
        available = max(1, width - name_width)
        chunks = textwrap.wrap(
            error_text, width=available, break_long_words=True, break_on_hyphens=False
        ) or [""]
        lines: list[Text] = []
        first = Text(no_wrap=True)
        _append_name(first, section.name, section.warning, name_width, accent)
        first.append(chunks[0], style=_resolve_style(error_style))
        if len(first.plain) > width:
            first.truncate(width)
        lines.append(first)
        for chunk in chunks[1:]:
            continuation = Text(no_wrap=True)
            continuation.append(" " * name_width)
            continuation.append(chunk, style=_resolve_style(error_style))
            if len(continuation.plain) > width:
                continuation.truncate(width)
            lines.append(continuation)
        return lines
    if section.generic:
        return _render_generic(section, width, name_width)

    accent = ui.ACCENT_STYLES.get(section.name, "accent.gemini")
    lines = []
    for index, row in enumerate(section.rows):
        label_cell, percent_cell, bar_cell, reset_cell, pace_cell = row
        line = Text(no_wrap=True)
        if index == 0:
            _append_name(line, section.name, section.warning, name_width, accent)
        else:
            line.append(" " * name_width)
        line.append(
            _pad_clip(_cell_plain(label_cell), _LABEL_WIDTH),
            style=_resolve_style(_cell_style(label_cell)),
        )
        percent_plain = _cell_plain(percent_cell)
        line.append(
            f"{_clip(percent_plain, 5):>5} ",
            style=_bold(_cell_style(percent_cell)),
        )
        if include_bar:
            _append_bar(line, bar_cell, bar_width)
        if include_reset:
            line.append(" " * _RESET_GAP)
            line.append(
                _pad_clip(_clip(_cell_plain(reset_cell), reset_width - 1), reset_width),
                style=_resolve_style(_cell_style(reset_cell)),
            )
        pace_plain = _cell_plain(pace_cell)
        if pace_plain:
            line.append(
                _pad_clip(pace_plain, _PACE_WIDTH)
                if include_reset
                else _clip(pace_plain, _PACE_WIDTH),
                style=_resolve_style(_cell_style(pace_cell)),
            )
        if len(line.plain) > width:
            line.truncate(width)
        lines.append(line)

    if section.credits is not None:
        label, value = section.credits
        line = Text(no_wrap=True)
        line.append(" " * name_width)
        line.append(label, style=_resolve_style("text.muted"))
        line.append("  ")
        line.append(value, style=_resolve_style("text.ink"))
        if len(line.plain) > width:
            line.truncate(width)
        lines.append(line)
    for badge_text, badge_style in section.badges:
        line = Text(no_wrap=True)
        line.append(" " * name_width)
        line.append(
            _clip(badge_text, max(0, width - name_width)), style=_resolve_style(badge_style)
        )
        lines.append(line)
    return lines


def _right_header_text(
    updated_at: datetime,
    next_refresh_seconds: int,
    *,
    updating: bool,
    update_elapsed: float,
    width: int,
) -> str:
    """Return the right-aligned header status for the current countdown state."""
    if updating:
        return f"refreshing {update_elapsed:0.1f}s"
    if width >= 70:
        return f"updated {updated_at:%H:%M} · refresh in {next_refresh_seconds}s"
    return f"{updated_at:%H:%M} · {next_refresh_seconds}s"


def _footer_keys(
    sort_option: str, fix_actions: dict[str, tuple[str, str, str]] | None, width: int
) -> list[tuple[str, str]]:
    """Return footer key hints in display order, without the sort name when narrow."""
    sort_label = ui.TUI_SORT_LABELS.get(sort_option, ui.TUI_SORT_LABELS["name"])
    keys: list[tuple[str, str]] = [
        ("s", f"sort: {sort_label}" if width >= 60 else "sort"),
        ("r", "refresh"),
        ("t", "History"),
        ("q", "quit"),
    ]
    if fix_actions:
        for key in sorted(fix_actions):
            keys.append((key, f"fix {fix_actions[key][0]}"))
    return keys


class _NowDashboard:
    """Renderable Now dashboard sized from the console's render options."""

    def __init__(
        self,
        snapshots: list[ProviderSnapshot],
        updated_at: datetime,
        next_refresh_seconds: int,
        *,
        updating: bool,
        update_elapsed: float,
        fix_actions: dict[str, tuple[str, str, str]] | None,
        sort_option: str,
    ) -> None:
        self.snapshots = snapshots
        self.updated_at = updated_at
        self.next_refresh_seconds = next_refresh_seconds
        self.updating = updating
        self.update_elapsed = update_elapsed
        self.fix_actions = fix_actions
        self.sort_option = sort_option
        self.sections = _prepare_sections(snapshots, updated_at, sort_option, fix_actions)

    def _body_lines(self, width: int, *, gap: bool) -> list[Text]:
        """Render all provider sections at width, optionally separating providers."""
        if not self.sections:
            return [Text("No providers configured.", style="text.muted")]
        lines: list[Text] = []
        for index, section in enumerate(self.sections):
            if gap and index > 0:
                lines.append(Text(""))
            lines.extend(_render_section(section, width))
        return lines

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        width = max(1, options.max_width)
        header = build_header(
            "Now",
            width,
            _right_header_text(
                self.updated_at,
                self.next_refresh_seconds,
                updating=self.updating,
                update_elapsed=self.update_elapsed,
                width=width,
            ),
        )
        footer = build_footer(_footer_keys(self.sort_option, self.fix_actions, width), width=width)
        body = self._body_lines(width, gap=True)
        final: list[RenderableType] = [header, Text(""), *body, Text(""), footer]
        height = options.height
        if height is not None and len(final) > height:
            body = self._body_lines(width, gap=False)
            final = [header, Text(""), *body, Text(""), footer]
            if len(final) > height:
                keep = max(0, height - 4)
                final = [header, Text(""), *body[:keep], Text(""), footer]
            if len(final) > height:
                final = final[: max(0, height)]
        yield from console.render(Group(*final), options)


def build_dashboard(
    snapshots: list[ProviderSnapshot],
    updated_at: datetime,
    next_refresh_seconds: int,
    *,
    updating: bool = False,
    update_elapsed: float = 0.0,
    fix_actions: dict[str, tuple[str, str, str]] | None = None,
    sort_option: str = "input",
) -> _NowDashboard:
    """Build the full Now dashboard as a renderable sized at render time."""
    return _NowDashboard(
        ui.merge_mistral_snapshots(snapshots),
        updated_at,
        next_refresh_seconds,
        updating=updating,
        update_elapsed=update_elapsed,
        fix_actions=fix_actions,
        sort_option=sort_option,
    )
