"""Regression coverage for Claude probe scheduling and failure backoff."""

from __future__ import annotations

import unittest
from datetime import datetime, timedelta, timezone

import gradus.__main__ as main_module

BASE = datetime(2026, 10, 2, 12, tzinfo=timezone.utc)


def _claude_payload(error: str, *, attempted_at: str | None = None) -> dict[str, object]:
    return {
        "schema_version": 2,
        "updated_at": BASE.isoformat(),
        "providers": [
            {
                "name": "Claude",
                "ok": False,
                "error": error,
                "data": {},
                "windows": [],
                "observed_at": None,
                "probe_attempted_at": attempted_at,
            }
        ],
    }


class ClaudeCollectorRecoveryTests(unittest.TestCase):
    def test_real_claude_failures_keep_normal_and_rate_limit_backoff(self) -> None:
        now = BASE + timedelta(seconds=10)
        failed = _claude_payload("HTTP 500 provider error", attempted_at=BASE.isoformat())
        auth = _claude_payload("Claude Code session expired", attempted_at=BASE.isoformat())
        limited = _claude_payload("HTTP 429 rate limited", attempted_at=BASE.isoformat())
        self.assertEqual(
            main_module._provider_next_probe_at(failed, "Claude", now),
            BASE + timedelta(seconds=600),
        )
        self.assertEqual(
            main_module._provider_next_probe_at(auth, "Claude", now),
            BASE + timedelta(seconds=600),
        )
        self.assertEqual(
            main_module._provider_next_probe_at(limited, "Claude", now),
            BASE + timedelta(seconds=3600),
        )

    def test_local_credential_failure_is_due_immediately(self) -> None:
        payload = _claude_payload(
            "Claude Code OAuth credentials unavailable "
            "(keychain item has no access token): run `claude auth login`",
            attempted_at=BASE.isoformat(),
        )
        now = BASE + timedelta(seconds=10)
        self.assertEqual(main_module._provider_next_probe_at(payload, "Claude", now), now)


if __name__ == "__main__":
    unittest.main()
