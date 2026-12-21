"""Tests for terminal key reading and escape-sequence decoding."""

from __future__ import annotations

import io
import os
from types import SimpleNamespace

from gradus.tui_keys import read_keys


def _read_pipe(payload: bytes) -> list[str]:
    """Write ``payload`` into an OS pipe and decode it with ``read_keys``."""
    read_fd, write_fd = os.pipe()
    try:
        if payload:
            os.write(write_fd, payload)
        os.close(write_fd)
        write_fd = -1
        with os.fdopen(read_fd, "rb", buffering=0) as stream:
            read_fd = -1
            return read_keys(stream)
    finally:
        if write_fd >= 0:
            os.close(write_fd)
        if read_fd >= 0:
            os.close(read_fd)


def test_csi_arrow_keys() -> None:
    assert _read_pipe(b"\x1b[A") == ["up"]
    assert _read_pipe(b"\x1b[B") == ["down"]
    assert _read_pipe(b"\x1b[C") == ["right"]
    assert _read_pipe(b"\x1b[D") == ["left"]


def test_ss3_arrow_keys() -> None:
    assert _read_pipe(b"\x1bOA") == ["up"]
    assert _read_pipe(b"\x1bOB") == ["down"]
    assert _read_pipe(b"\x1bOC") == ["right"]
    assert _read_pipe(b"\x1bOD") == ["left"]


def test_several_keys_in_one_read_preserve_order() -> None:
    assert _read_pipe(b"\x1b[A\x1bODj\x1b[CzQ") == ["up", "left", "j", "right", "z", "Q"]


def test_lone_escape_is_ignored() -> None:
    assert _read_pipe(b"\x1b") == []
    assert _read_pipe(b"\x1b\x1b[A") == ["up"]


def test_unknown_escape_sequences_are_ignored() -> None:
    assert _read_pipe(b"\x1b[5~") == []
    assert _read_pipe(b"\x1b[1;5A") == []
    assert _read_pipe(b"\x1bOP") == []
    assert _read_pipe(b"\x1b]0;title\x07") == []
    assert _read_pipe(b"\x1b[5~k\x1bOPq") == ["k", "q"]


def test_pipe_eof_returns_empty_list() -> None:
    assert _read_pipe(b"") == []


def test_fallback_stream_without_fileno() -> None:
    keys = iter(("j", "z", ""))
    fake_stdin = SimpleNamespace(read=lambda _n: next(keys))
    assert read_keys(fake_stdin) == ["j"]
    assert read_keys(fake_stdin) == ["z"]
    assert read_keys(fake_stdin) == []


def test_fallback_stream_with_unsupported_fileno() -> None:
    stream = io.StringIO("k")
    assert read_keys(stream) == ["k"]
    assert read_keys(stream) == []
