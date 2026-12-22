"""Tests for the credential-free, bounded schema-v2 history store."""

from __future__ import annotations

import json
import os
import stat
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

import gradus.history as history
import gradus.snapshot as snapshot_module
from gradus.history import (
    HISTORY_LOCK_NAME,
    HISTORY_SCHEMA_VERSION,
    HistoryStore,
    build_history_record,
    query_history,
    read_history_evidence,
    read_history_records,
    recent_auth_failure_count,
)
from gradus.providers import ProviderSnapshot

UTC = timezone.utc


def _iso(value: datetime | None) -> str | None:
    return value.isoformat() if value is not None else None


def _entry(
    name: str,
    updated_at: datetime,
    *,
    ok: bool = True,
    observed_at: datetime | None = None,
    error: str | None = None,
    data: dict[str, object] | None = None,
) -> dict[str, object]:
    return {
        "name": name,
        "ok": ok,
        "error": error,
        "windows": (
            [
                {
                    "id": "five_hour",
                    "percent_left": 91.25,
                    "reset_iso": "2026-01-01T17:00:00+00:00",
                    "window_hours": 5.0,
                    "pace_delta": -0.01,
                }
            ]
            if ok
            else []
        ),
        "data": data or {},
        "observed_at": _iso(observed_at if observed_at is not None else updated_at) if ok else None,
    }


def _payload(
    updated_at: datetime,
    entries: list[dict[str, object]] | None = None,
) -> dict[str, object]:
    return {
        "schema_version": 2,
        "updated_at": updated_at.isoformat(),
        "providers": entries or [_entry("Codex", updated_at)],
    }


def _provider_snapshots() -> list[ProviderSnapshot]:
    return [
        ProviderSnapshot(
            name="Antigravity",
            ok=True,
            source="api",
            data={"five_hour_percent_left": 91.25},
        ),
        ProviderSnapshot(
            name="OpenCode Go",
            ok=False,
            source="api",
            error="session expired: sign in at opencode.ai",
        ),
    ]


class HistoryRecordTests(unittest.TestCase):
    def test_record_has_safe_provenance_and_separate_probe_and_capacity(self) -> None:
        updated_at = datetime(2026, 1, 8, 12, tzinfo=UTC)
        payload = _payload(
            updated_at,
            [
                _entry(
                    "Antigravity",
                    updated_at,
                    data={"five_hour_percent_left": 91.25},
                ),
                _entry(
                    "Antigravity (Claude)",
                    updated_at,
                    data={"five_hour_percent_left": 76.5},
                ),
                _entry("OpenCode Go", updated_at, ok=False, error="session expired"),
                _entry("Codex", updated_at, ok=False, error="provider not enabled"),
            ],
        )

        record = build_history_record(payload, _provider_snapshots())

        assert record is not None
        self.assertEqual(record["history_schema_version"], HISTORY_SCHEMA_VERSION)
        self.assertEqual(record["snapshot"], payload)
        agy = record["provenance"]["Antigravity"]
        self.assertEqual(agy["method"], "POST")
        self.assertEqual(
            agy["endpoint"],
            "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        )
        self.assertEqual(agy["bucket_family"], "gemini-*")
        claude = record["provenance"]["Antigravity (Claude)"]
        self.assertEqual(claude["bucket_family"], "3p-*")
        self.assertEqual(claude["upstream_pool"], "Claude and GPT models")
        self.assertEqual(claude["downstream_policy"], "Sonnet target only")
        opencode = record["provenance"]["OpenCode Go"]
        self.assertEqual(
            opencode,
            {
                "provenance_available": True,
                "method": "GET",
                "route_template": "https://opencode.ai/zen/go/v1/usage",
                "observation": "host-observed capacity only",
            },
        )
        self.assertNotIn("workspace_identifiers", opencode)
        self.assertNotIn(
            "def39973159c7f0483d8793a822b8dbb10d067e12c65455fcb4608459ba0234f", json.dumps(record)
        )

        agy_observation = record["observations"]["Antigravity"]
        self.assertEqual(agy_observation["probe"], {"attempted": True, "reason": "success"})
        self.assertEqual(agy_observation["capacity"]["state"], "observed")
        self.assertFalse(agy_observation["capacity"]["synthetic"])
        self.assertTrue(record["observations"]["Antigravity (Claude)"]["capacity"]["synthetic"])
        self.assertEqual(
            record["observations"]["OpenCode Go"]["probe"],
            {"attempted": False, "reason": "auth_failure"},
        )
        self.assertEqual(record["observations"]["Codex"]["capacity"]["state"], "not_enabled")

    def test_capacity_state_precedence_and_timestamp_boundaries(self) -> None:
        updated_at = datetime(2026, 1, 8, 12, tzinfo=UTC)
        payload = _payload(
            updated_at,
            [
                _entry(
                    "failed",
                    updated_at,
                    ok=False,
                    observed_at=updated_at - timedelta(days=1),
                    error="connection timeout",
                ),
                _entry("disabled", updated_at, ok=False, error="provider not enabled"),
                _entry("observed", updated_at, observed_at=updated_at),
                _entry(
                    "carried",
                    updated_at,
                    observed_at=updated_at - timedelta(seconds=1),
                ),
                _entry(
                    "future",
                    updated_at,
                    observed_at=updated_at + timedelta(seconds=1),
                ),
            ],
        )
        record = build_history_record(payload, [])

        assert record is not None
        observations = record["observations"]
        self.assertEqual(observations["failed"]["capacity"]["state"], "failed")
        self.assertIsNone(observations["failed"]["capacity"]["observed_at"])
        self.assertEqual(observations["disabled"]["capacity"]["state"], "not_enabled")
        self.assertEqual(observations["observed"]["capacity"]["state"], "observed")
        self.assertEqual(observations["carried"]["capacity"]["state"], "carried")
        self.assertEqual(observations["future"]["capacity"]["state"], "invalid")

        naive = _payload(
            updated_at,
            [_entry("Codex", updated_at, observed_at=datetime(2026, 1, 8, 12))],
        )
        self.assertIsNone(build_history_record(naive, []))

    def test_rejects_raw_debug_and_credential_like_payloads(self) -> None:
        updated_at = datetime(2026, 1, 8, 12, tzinfo=UTC)
        raw_payload = _payload(
            updated_at,
            [_entry("Codex", updated_at, data={"raw_text": "cookie=secret"})],
        )
        self.assertIsNone(build_history_record(raw_payload, []))

        debug_payload = _payload(updated_at)
        debug_payload["providers"][0]["debug_detail"] = "provider debug output"
        self.assertIsNone(build_history_record(debug_payload, []))

        credential_payload = _payload(updated_at)
        credential_payload["providers"][0]["error"] = "authorization: Bearer secret"
        self.assertIsNone(build_history_record(credential_payload, []))


class HistoryStoreTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.history_dir = Path(self.tmpdir.name) / "history"
        self.store = HistoryStore(self.history_dir)
        self.snapshots: list[ProviderSnapshot] = []

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def _append(self, when: datetime) -> bool:
        return self.store.append(_payload(when), self.snapshots, now=when)

    def test_round_trip_requires_committed_candidate_and_hardens_files(self) -> None:
        updated_at = datetime(2026, 1, 8, 12, tzinfo=UTC)
        candidate = _payload(updated_at)
        mismatched = _payload(updated_at + timedelta(seconds=1))
        self.assertFalse(
            self.store.append(
                candidate, self.snapshots, committed_payload=mismatched, now=updated_at
            )
        )
        self.assertFalse(self.history_dir.exists())

        self.assertTrue(
            self.store.append(
                candidate, self.snapshots, committed_payload=candidate, now=updated_at
            )
        )
        records = read_history_records(self.history_dir)
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["snapshot"], candidate)
        partition = next(self.history_dir.glob("*.jsonl"))
        self.assertEqual(stat.S_IMODE(partition.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.history_dir.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE((self.history_dir / HISTORY_LOCK_NAME).stat().st_mode), 0o600)
        line = partition.read_text(encoding="utf-8")
        self.assertNotIn(" : ", line)
        self.assertTrue(line.endswith("\n"))

    def test_duplicate_and_non_monotonic_timestamps_are_rejected(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(first))
        self.assertFalse(self._append(first))
        self.assertFalse(self._append(first - timedelta(seconds=1)))
        self.assertTrue(self._append(first + timedelta(seconds=1)))
        self.assertEqual(len(self.store.records()), 2)

    def test_concurrent_appends_leave_a_valid_monotonic_partition(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        second = first + timedelta(seconds=1)
        with ThreadPoolExecutor(max_workers=2) as executor:
            outcomes = list(executor.map(self._append, (first, second)))

        self.assertGreaterEqual(sum(outcomes), 1)
        records = self.store.records()
        timestamps = [
            datetime.fromisoformat(record["snapshot"]["updated_at"]) for record in records
        ]
        self.assertEqual(timestamps, sorted(set(timestamps)))
        self.assertTrue(
            all(record["history_schema_version"] == HISTORY_SCHEMA_VERSION for record in records)
        )

    def test_incomplete_final_line_is_tolerated_and_repaired(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(first))
        partition = next(self.history_dir.glob("*.jsonl"))
        with partition.open("ab") as handle:
            handle.write(b'{"history_schema_version":')
        self.assertEqual(len(self.store.records()), 1)
        self.assertTrue(self._append(first + timedelta(seconds=1)))
        self.assertEqual(len(self.store.records()), 2)
        # Whole records start with the same bytes, so only the fragment is gone.
        self.assertEqual(partition.read_bytes().count(b'{"history_schema_version":'), 2)

    def test_append_preserves_prior_bytes_and_inode_and_grows_by_one_line(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(first))
        partition = next(self.history_dir.glob("*.jsonl"))
        before_bytes = partition.read_bytes()
        before_inode = partition.stat().st_ino

        self.assertTrue(self._append(first + timedelta(seconds=1)))

        after_bytes = partition.read_bytes()
        self.assertEqual(partition.stat().st_ino, before_inode)
        self.assertTrue(after_bytes.startswith(before_bytes))
        self.assertEqual(after_bytes[len(before_bytes) :].count(b"\n"), 1)
        self.assertEqual(len(self.store.records()), 2)

    def test_append_extends_a_partition_written_by_the_old_code(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        record = build_history_record(_payload(first), [])
        assert record is not None
        self.history_dir.mkdir(parents=True, mode=0o700)
        partition = self.history_dir / f"{first.date().isoformat()}.jsonl"
        # Byte-for-byte what the whole-file writer produced: compact, sorted,
        # newline-terminated, 0600.
        partition.write_text(
            json.dumps(
                record,
                ensure_ascii=True,
                allow_nan=False,
                separators=(",", ":"),
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        partition.chmod(0o600)
        before = (partition.stat().st_ino, partition.read_bytes())

        second = first + timedelta(seconds=1)
        self.assertTrue(self._append(second))

        self.assertEqual(partition.stat().st_ino, before[0])
        after = partition.read_bytes()
        self.assertTrue(after.startswith(before[1]))
        self.assertEqual(after.count(b"\n"), before[1].count(b"\n") + 1)
        self.assertEqual(len(self.store.records()), 2)

    def test_older_record_is_rejected_when_the_partition_holds_one_line(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(first))
        self.assertFalse(self._append(first))
        self.assertFalse(self._append(first - timedelta(seconds=1)))
        self.assertEqual(len(self.store.records()), 1)

    def test_tail_longer_than_one_read_chunk_loses_only_the_torn_line(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(first))
        partition = next(self.history_dir.glob("*.jsonl"))
        before = partition.read_bytes()
        partition.write_bytes(before + b"x" * (history._TAIL_CHUNK_BYTES * 2 + 7))

        self.assertTrue(self._append(first + timedelta(seconds=1)))

        self.assertTrue(partition.read_bytes().startswith(before))
        self.assertNotIn(b"x" * 64, partition.read_bytes())
        self.assertEqual(len(self.store.records()), 2)

    def test_whole_final_record_without_its_newline_is_kept(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(first))
        partition = next(self.history_dir.glob("*.jsonl"))
        partition.write_bytes(partition.read_bytes().rstrip(b"\n"))

        self.assertTrue(self._append(first + timedelta(seconds=1)))
        self.assertEqual(len(self.store.records()), 2)

    def test_symlinked_partition_is_refused(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(first))
        partition = next(self.history_dir.glob("*.jsonl"))
        victim = self.history_dir / "outside.jsonl"
        victim.write_text("sentinel\n", encoding="utf-8")
        partition.unlink()
        partition.symlink_to(victim)

        self.assertFalse(self._append(first + timedelta(seconds=1)))

        self.assertTrue(partition.is_symlink())
        self.assertEqual(victim.read_text(encoding="utf-8"), "sentinel\n")
        self.assertEqual(self.store.records(), [])

    def test_undecodable_partition_does_not_stop_appends_or_pruning(self) -> None:
        base = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(base))
        # Expired and undecodable: prune must unlink it without reading it.
        expired = self.history_dir / "2025-12-31.jsonl"
        expired.write_bytes(b'{"snapshot": "\xff\xfe"}\n')
        self.assertTrue(self.store.prune(now=base))
        self.assertFalse(expired.exists())
        # Retained and undecodable: the newest partition yields no bound, so
        # the monotonicity scan walks past it and the append still happens.
        newer = self.history_dir / f"{(base + timedelta(days=1)).date().isoformat()}.jsonl"
        newer.write_bytes(b'{"snapshot": "\xff\xfe"}\n')
        self.assertTrue(self._append(base + timedelta(seconds=1)))
        partition = self.history_dir / f"{base.date().isoformat()}.jsonl"
        self.assertEqual(len(partition.read_bytes().splitlines()), 2)

    def test_retention_keeps_exact_cutoff_and_deletes_expired_partition(self) -> None:
        base = datetime(2026, 1, 8, 12, tzinfo=UTC)
        expired = base - timedelta(days=8)
        cutoff = base - timedelta(days=7)
        self.assertTrue(self._append(expired))
        self.assertTrue(self._append(cutoff))
        self.assertTrue(self._append(base))

        timestamps = [
            datetime.fromisoformat(record["snapshot"]["updated_at"])
            for record in self.store.records()
        ]
        self.assertEqual(timestamps, [cutoff, base])
        self.assertFalse((self.history_dir / f"{expired.date().isoformat()}.jsonl").exists())
        self.assertTrue((self.history_dir / f"{cutoff.date().isoformat()}.jsonl").exists())

    def test_prune_unlinks_whole_partitions_and_never_rewrites_the_cutoff_day(self) -> None:
        base = datetime(2026, 1, 8, 12, tzinfo=UTC)
        cutoff = base - timedelta(days=7)
        # On the cutoff's date but before the cutoff instant: expired by
        # retention, yet its partition is not wholly older than the cutoff.
        straddling = cutoff.replace(hour=0, minute=1)
        self.assertTrue(self._append(straddling))
        self.assertTrue(self._append(base))
        partition = self.history_dir / f"{cutoff.date().isoformat()}.jsonl"
        before = (partition.stat().st_ino, partition.read_bytes())

        self.assertTrue(self._append(base + timedelta(seconds=1)))

        self.assertEqual(partition.stat().st_ino, before[0])
        self.assertEqual(partition.read_bytes(), before[1])

    def test_existing_permissions_are_hardened_on_read(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertTrue(self._append(first))
        partition = next(self.history_dir.glob("*.jsonl"))
        os.chmod(self.history_dir, 0o755)
        os.chmod(partition, 0o644)
        os.chmod(self.history_dir / HISTORY_LOCK_NAME, 0o644)

        self.assertEqual(len(self.store.records()), 1)
        self.assertEqual(stat.S_IMODE(self.history_dir.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(partition.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE((self.history_dir / HISTORY_LOCK_NAME).stat().st_mode), 0o600)

    def test_naive_retention_clock_does_not_write_a_record(self) -> None:
        candidate_time = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self.assertFalse(
            self.store.append(
                _payload(candidate_time),
                self.snapshots,
                now=datetime(2026, 1, 8, 12),
            )
        )
        self.assertFalse(self.history_dir.exists())


class HistoryQueryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.history_dir = Path(self.tmpdir.name) / "history"
        self.store = HistoryStore(self.history_dir)

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def _append(self, when: datetime, *, name: str = "Codex") -> None:
        payload = _payload(
            when,
            [_entry(name, when, data={"five_hour_percent_left": 91.25})],
        )
        self.assertTrue(
            self.store.append(
                payload,
                [ProviderSnapshot(name=name, ok=True, source="api", data={})],
                now=when,
            )
        )

    def test_nearest_prior_round_trips_fractional_windows_and_timezone(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        second = first + timedelta(minutes=1)
        self._append(first)
        self._append(second)

        result = query_history(
            ["2026-01-08T08:00:00-04:00", "2026-01-08T12:01:00+00:00"],
            providers=["Codex"],
            history_dir=self.history_dir,
        )

        self.assertFalse(result["executor_auth_verified"])
        self.assertEqual(result["history_status"], "ok")
        self.assertEqual(len(result["results"]), 2)
        self.assertTrue(result["results"][0]["verified"])
        self.assertEqual(result["results"][0]["distance_seconds"], 0.0)
        self.assertEqual(
            result["results"][0]["providers"]["Codex"]["windows"][0]["percent_left"],
            91.25,
        )
        self.assertEqual(result["results"][1]["distance_seconds"], 0.0)
        self.assertEqual(result["results"][1]["updated_at"], second.isoformat())

    def test_max_gap_and_missing_records_are_explicitly_unverified(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self._append(first)
        result = query_history(
            ["2026-01-08T11:59:00+00:00", "2026-01-09T12:00:00+00:00"],
            max_gap=10,
            history_dir=self.history_dir,
        )

        self.assertEqual(result["results"][0]["reason"], "no_prior_record")
        self.assertFalse(result["results"][0]["verified"])
        self.assertEqual(result["results"][1]["reason"], "max_gap_exceeded")
        self.assertFalse(result["results"][1]["verified"])
        self.assertGreater(result["results"][1]["distance_seconds"], 10)

    def test_shared_antigravity_claude_provenance_survives_query(self) -> None:
        updated_at = datetime(2026, 1, 8, 12, tzinfo=UTC)
        payload = _payload(
            updated_at,
            [
                _entry("Antigravity", updated_at, data={"five_hour_percent_left": 90}),
                _entry(
                    "Antigravity (Claude)",
                    updated_at,
                    data={"five_hour_percent_left": 42.5},
                ),
            ],
        )
        self.assertTrue(
            self.store.append(
                payload,
                [
                    ProviderSnapshot(
                        name="Antigravity",
                        ok=True,
                        source="api",
                        data={"five_hour_percent_left": 90},
                    )
                ],
                now=updated_at,
            )
        )

        result = query_history(
            [updated_at.isoformat()],
            providers=["Antigravity (Claude)"],
            history_dir=self.history_dir,
        )
        provider = result["results"][0]["providers"]["Antigravity (Claude)"]
        self.assertEqual(provider["capacity_origin"]["bucket_family"], "3p-*")
        self.assertEqual(provider["capacity_origin"]["upstream_pool"], "Claude and GPT models")
        self.assertEqual(provider["capacity_origin"]["downstream_policy"], "Sonnet target only")
        self.assertTrue(provider["synthetic"])

    def test_corrupt_history_is_not_presented_as_verified_and_partial_tail_is_tolerated(
        self,
    ) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self._append(first)
        partition = next(self.history_dir.glob("*.jsonl"))
        with partition.open("ab") as handle:
            handle.write(b'{"history_schema_version":1}\n')
            handle.write(b'{"history_schema_version":')

        records, status = read_history_evidence(self.history_dir)
        self.assertEqual(len(records), 1)
        self.assertEqual(status, "corrupt")
        result = query_history([first.isoformat()], history_dir=self.history_dir)
        self.assertEqual(result["results"][0]["reason"], "corrupt_history")
        self.assertFalse(result["results"][0]["verified"])

    def test_tampered_provenance_envelope_is_rejected(self) -> None:
        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self._append(first)
        partition = next(self.history_dir.glob("*.jsonl"))
        record = json.loads(partition.read_text(encoding="utf-8"))
        record["provenance"]["Codex"] = {
            "provenance_available": True,
            "credential": "should never be surfaced",
        }
        partition.write_text(json.dumps(record) + "\n", encoding="utf-8")

        records, status = read_history_evidence(self.history_dir)
        self.assertEqual(records, [])
        self.assertEqual(status, "corrupt")
        result = query_history([first.isoformat()], history_dir=self.history_dir)
        self.assertEqual(result["results"][0]["reason"], "corrupt_history")
        self.assertNotIn("should never be surfaced", json.dumps(result))

    def _write_retired_provider_record(self, when: datetime) -> Path:
        """Journal a record as written before the Cursor provider was removed."""
        self._append(when)
        path = next(self.history_dir.glob("*.jsonl"))
        record = json.loads(path.read_text(encoding="utf-8"))
        cursor = _entry("Cursor", when)
        cursor["data"] = {"retired_only_percent_left": 40.0}
        record["snapshot"]["providers"].append(cursor)
        record["provenance"]["Cursor"] = {"provenance_available": False}
        record["observations"]["Cursor"] = record["observations"]["Codex"]
        path.write_text(json.dumps(record) + "\n", encoding="utf-8")
        return path

    def test_records_naming_a_retired_provider_keep_the_other_providers(self) -> None:
        self._write_retired_provider_record(datetime(2026, 1, 1, 12, tzinfo=UTC))

        records, status = read_history_evidence(self.history_dir)

        self.assertEqual(status, "ok")
        names = [entry["name"] for entry in records[0]["snapshot"]["providers"]]
        self.assertEqual(names, ["Codex"])
        self.assertEqual(set(records[0]["provenance"]), {"Codex"})
        self.assertEqual(set(records[0]["observations"]), {"Codex"})

    def test_retired_provider_does_not_excuse_other_damage_in_the_record(self) -> None:
        path = self._write_retired_provider_record(datetime(2026, 1, 1, 12, tzinfo=UTC))
        record = json.loads(path.read_text(encoding="utf-8"))
        record["provenance"]["Codex"] = {"provenance_available": True}
        path.write_text(json.dumps(record) + "\n", encoding="utf-8")

        self.assertEqual(read_history_evidence(self.history_dir), ([], "corrupt"))

    def test_query_does_not_create_or_harden_history_files(self) -> None:
        missing = Path(self.tmpdir.name) / "missing-history"
        result = query_history(["2026-01-08T12:00:00+00:00"], history_dir=missing)
        self.assertEqual(result["history_status"], "missing")
        self.assertFalse(missing.exists())

        first = datetime(2026, 1, 8, 12, tzinfo=UTC)
        self._append(first)
        partition = next(self.history_dir.glob("*.jsonl"))
        os.chmod(self.history_dir, 0o755)
        os.chmod(partition, 0o644)
        before_dir = stat.S_IMODE(self.history_dir.stat().st_mode)
        before_file = stat.S_IMODE(partition.stat().st_mode)
        query_history([first.isoformat()], history_dir=self.history_dir)
        self.assertEqual(stat.S_IMODE(self.history_dir.stat().st_mode), before_dir)
        self.assertEqual(stat.S_IMODE(partition.stat().st_mode), before_file)


class HistoryReadCostTests(unittest.TestCase):
    """Reads must be bounded by the question asked, not by what is retained.

    Every append used to scan the whole journal three times -- once for the
    monotonicity check, once for the rolling auth-failure window, once for
    retention -- so the dashboard's cost per refresh grew with its own history
    until it was a multi-second freeze on the render thread. These lock that
    down at the only place it can be measured deterministically: how many
    partitions get opened.
    """

    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.history_dir = Path(self.tmpdir.name) / "history"
        self.store = HistoryStore(self.history_dir)

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def _append(self, when: datetime) -> bool:
        return self.store.append(_payload(when), [], now=when)

    def _seed_daily_partitions(self, base: datetime, days: int) -> None:
        """One record per day ending the day before ``base``, oldest first."""
        for offset in range(days, 0, -1):
            when = base - timedelta(days=offset)
            self.assertTrue(self._append(when))

    def _partitions_read_during_append(self, when: datetime) -> list[str]:
        opened: list[str] = []
        real_tail = history._last_valid_timestamp

        def counting_tail(path: Path):
            opened.append(Path(path).name)
            return real_tail(path)

        with patch.object(history, "_last_valid_timestamp", counting_tail):
            self.assertTrue(self._append(when))
        return opened

    def test_append_partition_reads_do_not_grow_with_retained_history(self) -> None:
        base = datetime(2026, 3, 15, 12, tzinfo=UTC)
        # A retention window wide enough to hold every seeded day, so the
        # difference under test is purely "how much history exists" and not
        # "how much of it expired".
        with patch.object(history, "HISTORY_RETENTION_DAYS", 90):
            self._seed_daily_partitions(base, days=30)
            self.assertEqual(len(list(self.history_dir.glob("*.jsonl"))), 30)
            deep = self._partitions_read_during_append(base)

        self.tearDown()
        self.setUp()

        with patch.object(history, "HISTORY_RETENTION_DAYS", 90):
            self._seed_daily_partitions(base, days=2)
            self.assertEqual(len(list(self.history_dir.glob("*.jsonl"))), 2)
            shallow = self._partitions_read_during_append(base)

        self.assertEqual(len(deep), len(shallow))
        self.assertLessEqual(len(deep), 2)

    def test_prune_leaves_partitions_inside_the_window_untouched(self) -> None:
        base = datetime(2026, 3, 15, 12, tzinfo=UTC)
        # Eight days back, so one partition is genuinely past the seven-day
        # boundary while the rest sit inside it. The record at exactly the
        # cutoff is retained, which is why the expired day has to be day eight.
        self._seed_daily_partitions(base, days=8)
        # Appends are the only writer and never replace a partition, so an
        # unchanged inode is proof a partition was never rewritten.
        before = {
            path.name: (path.stat().st_ino, path.read_bytes())
            for path in self.history_dir.glob("*.jsonl")
        }
        expired_partition = f"{(base - timedelta(days=8)).date().isoformat()}.jsonl"

        opened = self._partitions_read_during_append(base)

        # Only the newest partition is worth opening for the monotonicity
        # check; the fully-inside-the-window days are never read at all.
        self.assertNotIn(f"{(base - timedelta(days=3)).date().isoformat()}.jsonl", opened)
        self.assertLessEqual(len(opened), 3)
        self.assertFalse((self.history_dir / expired_partition).exists())
        for name, (inode, payload) in before.items():
            if name == expired_partition:
                continue
            path = self.history_dir / name
            self.assertTrue(path.exists(), name)
            self.assertEqual(path.stat().st_ino, inode, f"{name} was rewritten")
            self.assertEqual(path.read_bytes(), payload, name)

    def test_backdated_append_is_rejected_against_a_newer_partition(self) -> None:
        """The monotonicity check must still see across partition boundaries."""
        base = datetime(2026, 3, 15, 12, tzinfo=UTC)
        self.assertTrue(self._append(base))
        self.assertFalse(self._append(base - timedelta(days=1)))
        self.assertEqual(len(self.store.records()), 1)

    def test_first_record_of_a_new_day_is_accepted(self) -> None:
        base = datetime(2026, 3, 15, 12, tzinfo=UTC)
        self.assertTrue(self._append(base))
        self.assertTrue(self._append(base + timedelta(days=1)))
        self.assertEqual(len(self.store.records()), 2)


class AuthFailureJournalTests(unittest.TestCase):
    def _append_auth_failure(self, history_dir: Path, when: datetime) -> None:
        error = snapshot_module.ANTIGRAVITY_AUTH_RETRY_MESSAGE
        payload = _payload(when, [_entry("Antigravity", when, ok=False, error=error)])
        probe = ProviderSnapshot(
            name="Antigravity",
            ok=False,
            source="api",
            error=error,
            debug_detail="auth_failure",
        )
        self.assertTrue(HistoryStore(history_dir).append(payload, [probe], now=when))

    def test_window_spanning_utc_midnight_still_counts_the_prior_partition(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            history_dir = Path(tmp) / "history"
            now = datetime(2026, 3, 15, 0, 4, tzinfo=UTC)
            # Both failures land in the *previous* day's partition. 23:52 is
            # outside the 600s window, 23:58 inside it -- so a read scoped to
            # `now`'s date alone would wrongly report zero.
            self._append_auth_failure(history_dir, now - timedelta(minutes=12))
            self._append_auth_failure(history_dir, now - timedelta(minutes=6))
            self.assertEqual(
                [path.name for path in history_dir.glob("*.jsonl")], ["2026-03-14.jsonl"]
            )
            self.assertEqual(
                recent_auth_failure_count("Antigravity", as_of=now, history_dir=history_dir),
                1,
            )

    def test_counter_opens_only_the_partitions_its_window_spans(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            history_dir = Path(tmp) / "history"
            now = datetime(2026, 3, 15, 0, 4, tzinfo=UTC)
            for days_back in range(5, 0, -1):
                self._append_auth_failure(history_dir, now - timedelta(days=days_back))
            # Inside the window, on the previous UTC date.
            self._append_auth_failure(history_dir, now - timedelta(minutes=6))
            # Exactly at `now`, so it opens a partition on today's date without
            # being counted -- the window's upper bound is exclusive.
            self._append_auth_failure(history_dir, now)
            self.assertEqual(len(list(history_dir.glob("*.jsonl"))), 6)

            opened: list[str] = []
            real_read = history._read_partition_read_only

            def counting_read(path: Path):
                opened.append(Path(path).name)
                return real_read(path)

            with patch.object(history, "_read_partition_read_only", counting_read):
                count = recent_auth_failure_count("Antigravity", as_of=now, history_dir=history_dir)

            self.assertEqual(count, 1)
            self.assertEqual(sorted(opened), ["2026-03-14.jsonl", "2026-03-15.jsonl"])

    def test_counter_reads_prior_auth_failures_only_in_rolling_window(self) -> None:
        tmpdir = tempfile.TemporaryDirectory()
        history_dir = Path(tmpdir.name) / "history"
        try:
            now = datetime(2026, 1, 8, 12, tzinfo=UTC)
            for when in (now - timedelta(seconds=600), now - timedelta(seconds=300)):
                payload = _payload(
                    when,
                    [
                        _entry(
                            "Antigravity",
                            when,
                            ok=False,
                            error=snapshot_module.ANTIGRAVITY_AUTH_RETRY_MESSAGE,
                        )
                    ],
                )
                probe = ProviderSnapshot(
                    name="Antigravity",
                    ok=False,
                    source="api",
                    error=snapshot_module.ANTIGRAVITY_AUTH_RETRY_MESSAGE,
                    debug_detail="auth_failure",
                )
                self.assertTrue(HistoryStore(history_dir).append(payload, [probe], now=when))
            self.assertEqual(
                recent_auth_failure_count("Antigravity", as_of=now, history_dir=history_dir),
                1,
            )
        finally:
            tmpdir.cleanup()


class ProbeMetadataGraceMarkerTests(unittest.TestCase):
    """History must classify a graced tick by the constant, not a copy of it.

    `_probe_metadata` used to compare against a hand-copied duplicate of
    `ANTIGRAVITY_AUTH_RETRY_MESSAGE`.  Classification was correct, so nothing
    failed -- but rewording the constant would have silently reclassified every
    graced tick from `auth_failure` to `other_failure`, corrupting the history
    record with no test to catch it.  Patching the constant is what proves the
    duplicate is gone: a literal comparison cannot follow it.
    """

    @staticmethod
    def _classify(error: str) -> dict[str, object]:
        snapshot = ProviderSnapshot(name="Antigravity", ok=False, source="api", error=error)
        return history._probe_metadata(snapshot, {})

    def test_grace_marker_classifies_as_auth_failure(self) -> None:
        result = self._classify(snapshot_module.ANTIGRAVITY_AUTH_RETRY_MESSAGE)
        self.assertEqual(result, {"attempted": False, "reason": "auth_failure"})

    def test_classification_follows_a_reworded_constant(self) -> None:
        """The regression guard: a duplicated literal cannot follow this."""
        reworded = "Antigravity is refreshing"  # deliberately marker-free
        with patch.object(snapshot_module, "ANTIGRAVITY_AUTH_RETRY_MESSAGE", reworded):
            result = self._classify(reworded)
        self.assertEqual(result, {"attempted": False, "reason": "auth_failure"})

    def test_a_real_auth_error_is_still_auth_failure_not_grace(self) -> None:
        result = self._classify("Antigravity session expired: run `agy` to re-authenticate")
        self.assertEqual(result, {"attempted": False, "reason": "auth_failure"})


class OAuthOutageClassificationTests(unittest.TestCase):
    """An upstream OAuth outage is infrastructure trouble, not bad credentials.

    "oauth" contains "auth", so while the bare "auth" keyword matched errors,
    an OAuth endpoint outage was recorded as ``auth_failure`` -- the signal a
    graced provider alternates on, extending credential grace through an
    outage nobody can fix by re-authenticating.
    """

    @staticmethod
    def _classify(error: str) -> dict[str, object]:
        snapshot = ProviderSnapshot(name="Antigravity", ok=False, source="api", error=error)
        return history._probe_metadata(snapshot, {})

    def test_oauth_outage_is_transient_not_auth_failure(self) -> None:
        result = self._classify("Antigravity OAuth token endpoint returned http 503")
        self.assertEqual(result, {"attempted": True, "reason": "transient_failure"})

    def test_unauthorized_is_still_auth_failure(self) -> None:
        result = self._classify("Antigravity quota request returned 401 unauthorized")
        self.assertEqual(result, {"attempted": False, "reason": "auth_failure"})


class ClaudeProbeMetadataTests(unittest.TestCase):
    @staticmethod
    def _classify(error: str) -> dict[str, object]:
        snapshot = ProviderSnapshot(name="Claude", ok=False, source="api", error=error)
        return history._probe_metadata(snapshot, {})

    def test_exact_stale_marker_is_unattempted_transient_failure(self) -> None:
        self.assertEqual(
            self._classify(snapshot_module.CLAUDE_STALE_CREDENTIAL_MESSAGE),
            {"attempted": False, "reason": "transient_failure"},
        )

    def test_usage_unavailable_marker_is_unattempted_transient_failure(self) -> None:
        self.assertEqual(
            self._classify(snapshot_module.CLAUDE_USAGE_UNAVAILABLE_MESSAGE),
            {"attempted": False, "reason": "transient_failure"},
        )

    def test_refresh_metadata_unavailable_is_other_failure(self) -> None:
        self.assertEqual(
            self._classify(snapshot_module.CLAUDE_REFRESH_METADATA_UNAVAILABLE_MESSAGE),
            {"attempted": False, "reason": "other_failure"},
        )

    def test_unknown_claude_error_is_other_failure(self) -> None:
        self.assertEqual(
            self._classify("Claude Code usage response had an unexpected shape"),
            {"attempted": False, "reason": "other_failure"},
        )


if __name__ == "__main__":
    unittest.main()
