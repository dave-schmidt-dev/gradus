"""Non-blocking terminal key decoding for Gradus TUI loops."""

from __future__ import annotations

import io
import os
from typing import Any

_ARROW_MAP: dict[str, str] = {
    "A": "up",
    "B": "down",
    "C": "right",
    "D": "left",
}
_STRING_ESCAPE_PREFIXES = frozenset({"P", "X", "^", "_"})


def _consume_escape_sequence(data: str, start: int) -> tuple[str | None, int]:
    """Parse one escape sequence beginning at ``start`` (where ``data[start] == '\\x1b'``).

    Returns:
        A ``(logical_key, next_index)`` pair. ``logical_key`` is ``None`` for
        lone ESC or any unrecognized escape sequence.
    """
    length = len(data)
    if start + 1 >= length:
        return None, length

    second = data[start + 1]
    if second == "[":
        index = start + 2
        while index < length and 0x30 <= ord(data[index]) <= 0x3F:
            index += 1
        params = data[start + 2 : index]
        inter_start = index
        while index < length and 0x20 <= ord(data[index]) <= 0x2F:
            index += 1
        intermediates = data[inter_start:index]
        if index >= length:
            return None, length
        final = data[index]
        if 0x40 <= ord(final) <= 0x7E:
            key = _ARROW_MAP.get(final) if not params and not intermediates else None
            return key, index + 1
        return None, index + 1

    if second == "O":
        if start + 2 >= length:
            return None, length
        final = data[start + 2]
        return _ARROW_MAP.get(final), start + 3

    if second == "]":
        index = start + 2
        while index < length:
            if data[index] == "\x07":
                return None, index + 1
            if data[index] == "\x1b" and index + 1 < length and data[index + 1] == "\\":
                return None, index + 2
            index += 1
        return None, length

    if second in _STRING_ESCAPE_PREFIXES:
        index = start + 2
        while index < length:
            if data[index] == "\x1b" and index + 1 < length and data[index + 1] == "\\":
                return None, index + 2
            index += 1
        return None, length

    if second == "\x1b" or ord(second) < 0x20:
        return None, start + 1

    index = start + 1
    while index < length and 0x20 <= ord(data[index]) <= 0x2F:
        index += 1
    if index < length and 0x30 <= ord(data[index]) <= 0x7E:
        return None, index + 1
    return None, start + 1


def _decode_keys(data: str) -> list[str]:
    """Decode raw terminal input text into ordered logical key names."""
    keys: list[str] = []
    index = 0
    length = len(data)
    while index < length:
        char = data[index]
        if char == "\x1b":
            logical, index = _consume_escape_sequence(data, index)
            if logical is not None:
                keys.append(logical)
            continue
        if char.isprintable():
            keys.append(char)
        index += 1
    return keys


def _stream_fd(stream: Any) -> int | None:
    """Return a usable integer file descriptor for ``stream``, or ``None``."""
    fileno = getattr(stream, "fileno", None)
    if not callable(fileno):
        return None
    try:
        fd = fileno()
    except (AttributeError, OSError, io.UnsupportedOperation, TypeError, ValueError):
        return None
    if isinstance(fd, bool) or not isinstance(fd, int) or fd < 0:
        return None
    return fd


def read_keys(stream: Any) -> list[str]:
    """Read pending terminal input and decode logical key presses in order.

    Intended to be called after ``select.select`` reports ``stream`` readable.
    Reads all buffered bytes via ``os.read(fd, 1024)`` when a real file
    descriptor is available, falling back to ``stream.read(1)`` for fake test
    streams without a usable ``fileno()``.

    Args:
        stream: Input stream such as ``sys.stdin`` or a test double.

    Returns:
        Ordered list of logical keys (``"up"``, ``"down"``, ``"left"``,
        ``"right"``, or single printable characters). Returns ``[]`` on EOF,
        lone ESC, or ignored escape sequences.
    """
    fd = _stream_fd(stream)
    if fd is not None:
        try:
            raw = os.read(fd, 1024)
        except OSError:
            return []
        if not raw:
            return []
        return _decode_keys(raw.decode("utf-8", errors="ignore"))

    chunk = stream.read(1)
    if not chunk:
        return []
    if isinstance(chunk, bytes):
        text = chunk.decode("utf-8", errors="ignore")
    else:
        text = str(chunk)
    return _decode_keys(text)
