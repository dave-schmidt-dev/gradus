"""Shared header and footer chrome for Gradus TUI tabs."""

from __future__ import annotations

from collections.abc import Sequence

from rich.text import Text

_TABS: tuple[str, ...] = ("Now", "History")
_ACTIVE_TAB_STYLE = "bold color(234) on color(117)"


def _fit_right_text(right: str, available: int) -> str:
    """Shorten right-side header text only when needed to fit the remaining columns."""
    if available <= 0 or not right:
        return ""
    if len(right) <= available:
        return right
    if right.startswith("updated "):
        short = right.removeprefix("updated ")
        if len(short) <= available:
            return short
    if available == 1:
        return right[:1]
    return right[: available - 1] + "…"


def _assemble_header(active: str, width: int, right: str, *, compact: bool) -> Text:
    text = Text(no_wrap=True, overflow="crop")
    text.append("Gradus", style="text.cyan")
    text.stylize("bold", 0, len("Gradus"))
    text.append(" " if compact else "   ")
    for index, name in enumerate(_TABS):
        style = _ACTIVE_TAB_STYLE if name == active else "text.muted"
        text.append(f" {name} ", style=style)
        if not compact or index == 0:
            text.append(" ")
    if right:
        available = width - len(text.plain) - 1
        fitted = _fit_right_text(right, available)
        if fitted:
            pad = max(1, width - len(text.plain) - len(fitted))
            text.append(" " * pad)
            text.append(fitted, style="text.muted")
    if len(text.plain) > width:
        text.truncate(width)
    return text


def build_header(active: str, width: int, right: str) -> Text:
    """Build the single-line top bar with tab indicators and right-aligned status.

    Args:
        active: Name of the active tab (``"Now"`` or ``"History"``).
        width: Available terminal columns.
        right: Right-aligned status text (for example ``"updated 12:34"``).

    Returns:
        A single-line Rich ``Text`` guaranteed not to exceed ``width``.
    """
    if width <= 0:
        return Text("", no_wrap=True, overflow="crop")
    # Default left width: "Gradus   " (9) + " Now " (5) + " " (1) + " History " (9) + " " (1) = 25.
    default_left = 25
    compact = bool(right) and default_left + 1 + len(right) > width
    return _assemble_header(active, width, right, compact=compact)


def build_footer(keys: Sequence[tuple[str, str]], *, width: int | None = None) -> Text:
    """Build the single-line key-hint footer from ``(key, label)`` pairs.

    Args:
        keys: Ordered ``(key_hint, action_label)`` pairs.
        width: Optional maximum terminal width; when supplied, spacing tightens
            before truncating so the footer never wraps.

    Returns:
        A Rich ``Text`` with cyan key hints and muted action labels.
    """
    separators = ("   ", "  ", " ") if width is not None else ("   ",)
    rendered = Text(no_wrap=True, overflow="crop")
    for sep in separators:
        rendered = Text(no_wrap=True, overflow="crop")
        for index, (key, action) in enumerate(keys):
            if index > 0:
                rendered.append(sep, style="text.muted")
            rendered.append(key, style="text.cyan")
            rendered.append(f" {action}", style="text.muted")
        if width is None or len(rendered.plain) <= width:
            return rendered
    if width is not None and len(rendered.plain) > width:
        rendered.truncate(max(0, width))
    return rendered
