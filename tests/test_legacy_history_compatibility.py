"""Old history files must stay readable after the code that wrote them is gone."""

from __future__ import annotations

import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from gradus.history import build_history_record, read_history_evidence


class LegacyHistoryCompatibilityTests(unittest.TestCase):
    def test_history_record_with_removed_legacy_claude_error_still_loads(self) -> None:
        observed_at = datetime(2026, 9, 1, 12, tzinfo=timezone.utc)
        payload = {
            "schema_version": 2,
            "updated_at": observed_at.isoformat(),
            "providers": [
                {
                    "name": "Claude",
                    "ok": False,
                    "error": "legacy Claude snapshot unavailable",
                    "windows": [],
                    "data": {},
                    "observed_at": None,
                    "probe_attempted_at": None,
                }
            ],
        }
        record = build_history_record(payload, [])
        self.assertIsNotNone(record)

        with tempfile.TemporaryDirectory() as tmp:
            history_dir = Path(tmp) / "history"
            history_dir.mkdir(mode=0o700)
            partition = history_dir / "2026-09-01.jsonl"
            partition.write_text(json.dumps(record) + "\n", encoding="utf-8")
            partition.chmod(0o600)
            records, status = read_history_evidence(history_dir)

        self.assertEqual(status, "ok")
        self.assertEqual(len(records), 1)
        claude = next(
            entry for entry in records[0]["snapshot"]["providers"] if entry["name"] == "Claude"
        )
        self.assertEqual(claude["error"], "legacy Claude snapshot unavailable")


if __name__ == "__main__":
    unittest.main()
