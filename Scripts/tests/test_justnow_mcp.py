"""Focused checks for the local JustNow MCP server.

Fixtures are synthetic SQLite files in a temporary directory. Nothing here
reads or writes ~/Library/Application Support/JustNow.
"""

from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
import unittest
import uuid
from datetime import datetime, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "Scripts"))

from justnow_mcp.server import JustNowServer
from justnow_mcp.store import HistoryStore, StoreError, default_storage_directory, tokenize


SECRET_FILENAME = "SECRET-PAYLOAD-NAME.jpg"
SECRET_THUMBNAIL = "SECRET-THUMB-NAME.jpg"
WAL_MARKER = "WAL-SECRET-SHOULD-NOT-LEAK"
STATUS_SECRET = "SECRET-OCR-LEAKED-INTO-STATUS"
IMAGE_MARKER = "IMAGE-BYTES-SHOULD-NOT-LEAK"


def _iso(timestamp: float) -> str:
    return (
        datetime.fromtimestamp(timestamp, timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )


class SyntheticStore:
    def __init__(self, root: Path):
        self.root = root
        root.mkdir(parents=True, exist_ok=True)
        self.frames = sqlite3.connect(root / "frames.sqlite")
        self.text = sqlite3.connect(root / "text_cache.sqlite")
        self.frames.executescript(
            """
            CREATE TABLE frames (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                captured_at REAL NOT NULL,
                perceptual_hash BLOB NOT NULL,
                filename TEXT NOT NULL UNIQUE,
                thumbnail_filename TEXT NOT NULL UNIQUE,
                file_size INTEGER NOT NULL,
                display_id TEXT,
                display_name TEXT
            );
            CREATE TABLE frame_spans (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                frame_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                started_at REAL NOT NULL,
                observed_through_at REAL NOT NULL,
                observation_count INTEGER NOT NULL,
                display_id TEXT,
                display_name TEXT
            );
            """
        )
        self.text.executescript(
            """
            CREATE TABLE frame_text (
                frame_id TEXT PRIMARY KEY,
                timestamp REAL NOT NULL,
                text TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE frame_text_fts USING fts5(
                frame_id UNINDEXED,
                text,
                tokenize = 'unicode61 remove_diacritics 2'
            );
            """
        )

    def add_frame(
        self,
        text: str,
        captured_at: float,
        display_name: str = "Synthetic Display",
        file_size: int = 128,
    ) -> str:
        frame_id = str(uuid.uuid4()).upper()
        self.frames.execute(
            """
            INSERT INTO frames (
                id, captured_at, perceptual_hash, filename, thumbnail_filename,
                file_size, display_id, display_name
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                frame_id,
                captured_at,
                b"\x00" * 8,
                f"{frame_id}-{SECRET_FILENAME}",
                f"{frame_id}-{SECRET_THUMBNAIL}",
                file_size,
                "DISPLAY-1",
                display_name,
            ),
        )
        self.frames.execute(
            """
            INSERT INTO frame_spans (
                id, frame_id, session_id, started_at, observed_through_at,
                observation_count, display_id, display_name
            ) VALUES (?, ?, ?, ?, ?, 1, ?, ?)
            """,
            (
                str(uuid.uuid4()).upper(),
                frame_id,
                "SESSION",
                captured_at,
                captured_at + 2,
                "DISPLAY-1",
                display_name,
            ),
        )
        self.text.execute(
            "INSERT INTO frame_text (frame_id, timestamp, text) VALUES (?, ?, ?)",
            (frame_id, captured_at, text),
        )
        self.text.execute(
            "INSERT INTO frame_text_fts (frame_id, text) VALUES (?, ?)",
            (frame_id, text),
        )
        self.frames.commit()
        self.text.commit()
        return frame_id

    def close(self) -> None:
        self.frames.close()
        self.text.close()

    def write_decoys(self) -> None:
        frames = self.root / "frames"
        frames.mkdir(exist_ok=True)
        (frames / SECRET_FILENAME).write_bytes(IMAGE_MARKER.encode())
        (self.root / "not-exported.txt").write_text(WAL_MARKER, encoding="utf-8")

    def snapshot(self) -> dict[str, bytes]:
        snapshots = {}
        for path in sorted(self.root.rglob("*")):
            if path.is_file() and not path.is_symlink():
                snapshots[str(path.relative_to(self.root))] = path.read_bytes()
        return snapshots


def _payload(result: dict) -> dict:
    body = json.loads(result["result"]["content"][0]["text"])
    return body


class JustNowMCPTests(unittest.TestCase):
    def setUp(self):
        import tempfile

        self._temporary = tempfile.TemporaryDirectory()
        self.root = Path(self._temporary.name) / "justnow-mcp-secret-dir"
        self.store = SyntheticStore(self.root)
        self.alpha = self.store.add_frame(
            "SYNTHETIC alpha token on the café menu",
            1_700_000_000,
        )
        self.beta = self.store.add_frame(
            "SYNTHETIC beta token 東京駅",
            1_700_000_100,
        )
        self.dots = self.store.add_frame("wait ... now", 1_700_000_200)
        self.store.write_decoys()
        self.store.close()
        self.before = self._snapshot()
        self.server = JustNowServer(
            storage_directory=self.root,
            app_running=lambda: True,
        )

    def _snapshot(self) -> dict[str, bytes]:
        snapshots = {}
        for path in sorted(self.root.rglob("*")):
            if path.is_file() and not path.is_symlink():
                snapshots[str(path.relative_to(self.root))] = path.read_bytes()
        return snapshots

    def tearDown(self):
        self._temporary.cleanup()

    def test_tokeniser_matches_app_search_tokens(self):
        self.assertEqual(
            tokenize("Hello, World! v2.1_beta"),
            ["hello", "world", "v2", "1", "beta"],
        )
        self.assertEqual(tokenize("... !!! ---"), [])

    def test_default_storage_directory_is_application_support(self):
        self.assertEqual(
            default_storage_directory(Path("/Users/example")),
            Path("/Users/example/Library/Application Support/JustNow"),
        )

    def test_search_list_and_read_hide_paths_images_and_database_names(self):
        search = self.server.handle(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {
                    "name": "search_screen_history",
                    "arguments": {"query": "cafe alpha", "limit": 5},
                },
            }
        )
        body = _payload(search)
        self.assertEqual(body["matches"][0]["captureId"], self.alpha)
        self.assertEqual(body["matches"][0]["displayName"], "Synthetic Display")
        self.assertTrue(body["matches"][0]["durable"])
        self.assertIn("café", body["matches"][0]["snippet"])
        self.assertNotIn(SECRET_FILENAME, json.dumps(body))

        listed = _payload(
            self.server.handle(
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {"name": "list_recent_captures", "arguments": {"limit": 10}},
                }
            )
        )
        self.assertEqual(
            [item["captureId"] for item in listed["captures"]],
            [self.dots, self.beta, self.alpha],
        )
        self.assertEqual(listed["captures"][0]["fileSize"], 128)
        self.assertEqual(listed["captures"][0]["visibleThrough"], _iso(1_700_000_202))
        rendered = json.dumps(listed)
        for secret in (
            SECRET_FILENAME,
            SECRET_THUMBNAIL,
            WAL_MARKER,
            IMAGE_MARKER,
            "frames.sqlite",
            str(self.root),
        ):
            self.assertNotIn(secret, rendered)

        text = _payload(
            self.server.handle(
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {
                        "name": "read_capture_text",
                        "arguments": {"capture_id": self.beta.lower()},
                    },
                }
            )
        )
        self.assertEqual(text["text"], "SYNTHETIC beta token 東京駅")
        self.assertFalse(text["truncated"])
        self.assertEqual(self._snapshot(), self.before)

    def test_non_ascii_and_punctuation_queries_match_indexed_text(self):
        tokyo = _payload(
            self.server.handle(
                _call(
                    "search_screen_history",
                    {"query": "東京", "limit": 5},
                )
            )
        )
        self.assertEqual([item["captureId"] for item in tokyo["matches"]], [self.beta])

        dots = _payload(
            self.server.handle(
                _call("search_screen_history", {"query": "..."})
            )
        )
        self.assertEqual([item["captureId"] for item in dots["matches"]], [self.dots])

        since = _payload(
            self.server.handle(
                _call(
                    "search_screen_history",
                    {"query": "SYNTHETIC", "since": _iso(1_700_000_050)},
                )
            )
        )
        self.assertEqual(
            [item["captureId"] for item in since["matches"]],
            [self.beta],
        )

    def test_mixed_language_search_stops_after_enough_literal_matches(self):
        root = Path(self._temporary.name) / "mixed-language-store"
        root.mkdir()
        connection = sqlite3.connect(root / "text_cache.sqlite")
        connection.executescript(
            """
            CREATE TABLE frame_text (
                frame_id TEXT PRIMARY KEY,
                timestamp REAL NOT NULL,
                text TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE frame_text_fts USING fts5(
                frame_id UNINDEXED,
                text,
                tokenize = 'unicode61 remove_diacritics 2'
            );
            """
        )
        rows = []
        for index in range(10):
            rows.append((f"FILL-{index}", 3_000_000_000 - index, f"common filler {index}"))
        for index in range(5):
            rows.append((f"HIT-{index}", 2_000_000_000 - index, f"common 東京 hit {index}"))
        for index in range(2000):
            rows.append((f"OLD-{index}", 1_000_000_000 - index, f"common older OLDER-ONLY {index}"))
        connection.executemany(
            "INSERT INTO frame_text (frame_id, timestamp, text) VALUES (?, ?, ?)",
            rows,
        )
        connection.executemany(
            "INSERT INTO frame_text_fts (frame_id, text) VALUES (?, ?)",
            [(frame_id, text) for frame_id, _timestamp, text in rows],
        )
        connection.commit()
        connection.close()

        import justnow_mcp.store as store_module

        seen = {"rows": 0}
        original = store_module._iter_fts

        def counting(*args, **kwargs):
            for row in original(*args, **kwargs):
                seen["rows"] += 1
                yield row

        store_module._iter_fts = counting
        try:
            server = JustNowServer(storage_directory=root, app_running=lambda: True)
            body = _payload(
                server.handle(
                    _call("search_screen_history", {"query": "common 東京", "limit": 5})
                )
            )
        finally:
            store_module._iter_fts = original

        self.assertEqual(
            [item["captureId"] for item in body["matches"]],
            [f"HIT-{index}" for index in range(5)],
        )
        self.assertNotIn("OLDER-ONLY", json.dumps(body))
        self.assertEqual(seen["rows"], 5)

        executed_sql: list[str] = []
        traced = sqlite3.connect(root / "text_cache.sqlite")
        traced.row_factory = sqlite3.Row
        traced.set_trace_callback(executed_sql.append)
        try:
            store_module._search_text(traced, "common 東京", 5, None)
        finally:
            traced.close()
        self.assertTrue(any("LIMIT 5" in statement for statement in executed_sql))

    def test_search_does_not_treat_the_query_as_sql(self):
        result = self.server.handle(
            _call(
                "search_screen_history",
                {"query": '"; DROP TABLE frame_text; --'},
            )
        )
        self.assertFalse(result["result"]["isError"])
        self.assertEqual(_payload(result)["matches"], [])
        connection = sqlite3.connect(self.root / "text_cache.sqlite")
        try:
            count = connection.execute("SELECT COUNT(*) FROM frame_text").fetchone()[0]
        finally:
            connection.close()
        self.assertEqual(count, 3)

    def test_limits_and_unknown_arguments_are_rejected(self):
        fixture = SyntheticStore.__new__(SyntheticStore)
        fixture.root = self.root
        fixture.frames = sqlite3.connect(self.root / "frames.sqlite")
        fixture.text = sqlite3.connect(self.root / "text_cache.sqlite")
        try:
            for index in range(55):
                fixture.add_frame(f"bulkcap item {index}", 1_800_000_000 + index)
        finally:
            fixture.close()

        too_many = _payload(
            self.server.handle(
                _call("list_recent_captures", {"limit": 1000})
            )
        )
        self.assertEqual(len(too_many["captures"]), 50)
        searched = _payload(
            self.server.handle(
                _call("search_screen_history", {"query": "bulkcap", "limit": 100})
            )
        )
        self.assertEqual(len(searched["matches"]), 20)

        rejected = self.server.handle(
            _call(
                "search_screen_history",
                {"query": "alpha", "include_images": True, "path": "/tmp/export"},
            )
        )
        self.assertTrue(rejected["result"]["isError"])
        self.assertNotIn("/tmp/export", rejected["result"]["content"][0]["text"])

        unknown = self.server.handle(
            _call("export_images", {})
        )
        self.assertTrue(unknown["result"]["isError"])
        self.assertIn("Unknown tool", unknown["result"]["content"][0]["text"])

    def test_read_truncates_one_capture_and_unknown_ids_fail_closed(self):
        long_id = self._reopen_and_add("x" * 40_000, 1_700_000_300)
        text = _payload(
            self.server.handle(_call("read_capture_text", {"capture_id": long_id}))
        )
        self.assertTrue(text["truncated"])
        self.assertEqual(text["characterCount"], 40_000)
        self.assertEqual(len(text["text"]), 32_000)
        self.assertNotIn(SECRET_FILENAME, json.dumps(text))

        missing = self.server.handle(
            _call(
                "read_capture_text",
                {"capture_id": "00000000-0000-0000-0000-000000000000"},
            )
        )
        self.assertTrue(missing["result"]["isError"])
        self.assertNotIn("frame_text", missing["result"]["content"][0]["text"])

    def test_status_reports_recording_and_drops_unexpected_fields(self):
        (self.root / "agent-status.json").write_text(
            json.dumps(
                {
                    "version": 1,
                    "updatedAt": "2026-12-15T08:00:00Z",
                    "captureStatus": "pausedByUser",
                    "recording": "off",
                    "screenRecordingPermission": "granted",
                    "appVersion": "1.5.10",
                    "appBuild": "42",
                    "text": STATUS_SECRET,
                    "filename": SECRET_FILENAME,
                    "path": str(self.root),
                }
            ),
            encoding="utf-8",
        )
        status = _payload(self.server.handle(_call("get_app_status", {})))
        self.assertEqual(status["recording"], "off")
        self.assertEqual(status["screenRecordingPermission"], "granted")
        self.assertEqual(status["captureStatus"], "pausedByUser")
        self.assertEqual(status["appRunning"], True)
        rendered = json.dumps(status)
        self.assertNotIn(STATUS_SECRET, rendered)
        self.assertNotIn(SECRET_FILENAME, rendered)
        self.assertNotIn(str(self.root), rendered)

        stopped = JustNowServer(storage_directory=self.root, app_running=lambda: False)
        (self.root / "agent-status.json").write_text(
            json.dumps(
                {
                    "version": 1,
                    "updatedAt": "2026-12-15T08:00:00Z",
                    "captureStatus": "active",
                    "recording": "on",
                    "screenRecordingPermission": "granted",
                }
            ),
            encoding="utf-8",
        )
        quiet = _payload(stopped.handle(_call("get_app_status", {})))
        self.assertEqual(quiet["recording"], "off")
        self.assertEqual(quiet["screenRecordingPermission"], "granted")
        self.assertIn("not running", quiet["detail"])

    def test_poisoned_status_values_are_not_echoed(self):
        (self.root / "agent-status.json").write_text(
            json.dumps(
                {
                    "version": 1,
                    "updatedAt": "not-a-date",
                    "captureStatus": STATUS_SECRET,
                    "recording": STATUS_SECRET,
                    "screenRecordingPermission": "granted",
                }
            ),
            encoding="utf-8",
        )
        status = _payload(
            self.server.handle(_call("get_app_status", {}))
        )
        rendered = json.dumps(status)
        self.assertNotIn(STATUS_SECRET, rendered)
        self.assertEqual(status["recording"], "unknown")
        self.assertIsNone(status["captureStatus"])
        self.assertEqual(status["screenRecordingPermission"], "granted")

    def test_malformed_status_types_stay_inside_one_request(self):
        (self.root / "agent-status.json").write_text(
            json.dumps(
                {
                    "version": 1,
                    "updatedAt": "2026-12-15T08:00:00Z",
                    "captureStatus": ["active"],
                    "recording": ["on"],
                    "screenRecordingPermission": {"granted": True},
                    "appVersion": ["1.5.10"],
                }
            ),
            encoding="utf-8",
        )
        status = _payload(self.server.handle(_call("get_app_status", {})))
        follow_up = _payload(self.server.handle(_call("get_app_status", {})))
        self.assertEqual(status["recording"], "unknown")
        self.assertEqual(status["screenRecordingPermission"], "unknown")
        self.assertIsNone(status["captureStatus"])
        self.assertNotIn("appVersion", status)
        self.assertEqual(status["statusPublishedAt"], "2026-12-15T08:00:00Z")
        self.assertEqual(follow_up["recording"], "unknown")

        completed = subprocess.run(
            [sys.executable, str(REPO_ROOT / "Scripts" / "justnow-mcp")],
            input="".join(
                json.dumps(message) + "\n"
                for message in (
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "tools/call",
                        "params": {"name": "get_app_status", "arguments": {}},
                    },
                    {"jsonrpc": "2.0", "id": 2, "method": "ping"},
                )
            ),
            text=True,
            capture_output=True,
            timeout=5,
            env={**os.environ, "JUSTNOW_STORAGE_DIRECTORY": str(self.root)},
            check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        responses = [json.loads(line) for line in completed.stdout.splitlines() if line.strip()]
        self.assertEqual([response["id"] for response in responses], [1, 2])
        stdio_status = json.loads(responses[0]["result"]["content"][0]["text"])
        self.assertEqual(stdio_status["screenRecordingPermission"], "unknown")
        self.assertNotIn("granted", json.dumps(stdio_status))

    def test_symlink_store_is_not_followed(self):
        outside = Path(self._temporary.name) / "outside-secret.txt"
        outside.write_text(STATUS_SECRET, encoding="utf-8")
        linked = Path(self._temporary.name) / "linked-store"
        linked.symlink_to(self.root, target_is_directory=True)
        server = JustNowServer(storage_directory=linked, app_running=lambda: True)
        result = server.handle(_call("list_recent_captures", {}))
        self.assertTrue(result["result"]["isError"])
        self.assertNotIn(STATUS_SECRET, result["result"]["content"][0]["text"])
        self.assertEqual(outside.read_text(encoding="utf-8"), STATUS_SECRET)

    def test_readonly_connection_cannot_write(self):
        from justnow_mcp.store import _connect_readonly

        connection = _connect_readonly(self.root / "frames.sqlite")
        try:
            with self.assertRaises(sqlite3.Error):
                connection.execute("DELETE FROM frames")
        finally:
            connection.close()
        self.assertEqual(self._snapshot(), self.before)

    def test_missing_store_does_not_create_files(self):
        empty = Path(self._temporary.name) / "missing-store"
        server = JustNowServer(storage_directory=empty, app_running=lambda: None)
        result = server.handle(_call("search_screen_history", {"query": "alpha"}))
        self.assertTrue(result["result"]["isError"])
        self.assertFalse(empty.exists())
        status = _payload(server.handle(_call("get_app_status", {})))
        self.assertEqual(status["recording"], "unknown")
        self.assertEqual(status["screenRecordingPermission"], "unknown")
        self.assertIsNone(status["appRunning"])

    def test_stdio_handshake_lists_only_the_history_tools(self):
        messages = [
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "test", "version": "0"},
                },
            },
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {
                    "name": "get_app_status",
                    "arguments": {},
                },
            },
        ]
        completed = subprocess.run(
            [sys.executable, str(REPO_ROOT / "Scripts" / "justnow-mcp")],
            input="".join(json.dumps(message) + "\n" for message in messages),
            text=True,
            capture_output=True,
            timeout=5,
            env={
                **os.environ,
                "JUSTNOW_STORAGE_DIRECTORY": str(self.root),
            },
            check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        responses = [json.loads(line) for line in completed.stdout.splitlines() if line.strip()]
        self.assertEqual([response["id"] for response in responses], [1, 2, 3])
        self.assertEqual(responses[0]["result"]["serverInfo"]["name"], "justnow")
        names = [tool["name"] for tool in responses[1]["result"]["tools"]]
        self.assertEqual(
            names,
            [
                "search_screen_history",
                "list_recent_captures",
                "read_capture_text",
                "get_app_status",
            ],
        )
        self.assertNotIn("image", " ".join(names))
        status = json.loads(responses[2]["result"]["content"][0]["text"])
        self.assertNotEqual(status["appRunning"], True)
        if status["appRunning"] is False:
            self.assertEqual(status["recording"], "off")
        else:
            self.assertEqual(status["recording"], "unknown")
        self.assertEqual(status["screenRecordingPermission"], "unknown")
        self.assertNotIn(str(self.root), completed.stdout)
        self.assertNotIn(WAL_MARKER, completed.stdout)
        self.assertNotIn(WAL_MARKER, completed.stderr)

    def test_status_filename_matches_the_app_publisher(self):
        source = (REPO_ROOT / "JustNow" / "Utilities" / "AgentStatusPublisher.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn('static let filename = "agent-status.json"', source)
        self.assertIn('recording: captureStatus.agentRecordingOn ? "on" : "off"', source)
        self.assertIn(
            'screenRecordingPermission: hasScreenRecordingPermission ? "granted" : "notGranted"',
            source,
        )

    def test_direct_store_refuses_a_symlinked_database(self):
        moved = Path(self._temporary.name) / "frames-real.sqlite"
        database = self.root / "frames.sqlite"
        database.rename(moved)
        before = moved.read_bytes()
        database.symlink_to(moved)
        store = HistoryStore(self.root)
        with self.assertRaises(StoreError):
            store.list_recent(5)
        self.assertEqual(moved.read_bytes(), before)
        self.assertFalse((self.root / "frames.sqlite-wal").exists())

    def test_live_wal_rows_stay_readable_without_rewriting_the_database(self):
        root = Path(self._temporary.name) / "wal-store"
        root.mkdir()
        frames = _open_wal(root / "frames.sqlite")
        text = _open_wal(root / "text_cache.sqlite")
        frames.executescript(
            """
            CREATE TABLE frames (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                captured_at REAL NOT NULL,
                perceptual_hash BLOB NOT NULL,
                filename TEXT NOT NULL UNIQUE,
                thumbnail_filename TEXT NOT NULL UNIQUE,
                file_size INTEGER NOT NULL,
                display_id TEXT,
                display_name TEXT
            );
            CREATE TABLE frame_spans (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                frame_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                started_at REAL NOT NULL,
                observed_through_at REAL NOT NULL,
                observation_count INTEGER NOT NULL,
                display_id TEXT,
                display_name TEXT
            );
            """
        )
        text.executescript(
            """
            CREATE TABLE frame_text (
                frame_id TEXT PRIMARY KEY,
                timestamp REAL NOT NULL,
                text TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE frame_text_fts USING fts5(
                frame_id UNINDEXED,
                text,
                tokenize = 'unicode61 remove_diacritics 2'
            );
            """
        )
        frame_id = str(uuid.uuid4()).upper()
        frames.execute(
            """
            INSERT INTO frames (
                id, captured_at, perceptual_hash, filename, thumbnail_filename,
                file_size, display_name
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (frame_id, 1_700_000_500, b"\x11" * 8, SECRET_FILENAME, SECRET_THUMBNAIL, 10, "WAL Display"),
        )
        text.execute(
            "INSERT INTO frame_text (frame_id, timestamp, text) VALUES (?, ?, ?)",
            (frame_id, 1_700_000_500, "WALONLY synthetic sentence"),
        )
        text.execute(
            "INSERT INTO frame_text_fts (frame_id, text) VALUES (?, ?)",
            (frame_id, "WALONLY synthetic sentence"),
        )
        frames.commit()
        text.commit()
        frames.close()
        text.close()
        before = _durable_bytes(root)
        server = JustNowServer(storage_directory=root, app_running=lambda: True)
        body = _payload(server.handle(_call("search_screen_history", {"query": "WALONLY"})))
        self.assertEqual(body["matches"][0]["captureId"], frame_id)
        self.assertEqual(body["matches"][0]["displayName"], "WAL Display")
        self.assertNotIn(SECRET_FILENAME, json.dumps(body))
        self.assertEqual(_durable_bytes(root), before)

    def test_truncated_live_wal_does_not_open_immutable(self):
        from justnow_mcp.store import _connect_readonly

        root = Path(self._temporary.name) / "truncated-wal-store"
        root.mkdir()
        db_path = root / "text_cache.sqlite"
        writer = sqlite3.connect(db_path)
        try:
            writer.execute("PRAGMA journal_mode=WAL")
            writer.executescript(
                """
                CREATE TABLE frame_text (
                    frame_id TEXT PRIMARY KEY,
                    timestamp REAL NOT NULL,
                    text TEXT NOT NULL
                );
                """
            )
            writer.execute(
                "INSERT INTO frame_text (frame_id, timestamp, text) VALUES (?, ?, ?)",
                (str(uuid.uuid4()).upper(), 1_700_000_000, "before truncate"),
            )
            writer.commit()
            writer.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            wal_path = Path(str(db_path) + "-wal")
            shm_path = Path(str(db_path) + "-shm")
            self.assertTrue(wal_path.exists())
            self.assertEqual(wal_path.stat().st_size, 0)
            self.assertTrue(shm_path.exists())

            reader = _connect_readonly(db_path)
            try:
                after_id = str(uuid.uuid4()).upper()
                writer.execute(
                    "INSERT INTO frame_text (frame_id, timestamp, text) VALUES (?, ?, ?)",
                    (after_id, 1_700_000_100, "after truncate"),
                )
                writer.commit()
                rows = reader.execute(
                    "SELECT frame_id FROM frame_text ORDER BY timestamp DESC"
                ).fetchall()
                self.assertEqual(rows[0]["frame_id"], after_id)
            finally:
                reader.close()
        finally:
            writer.close()

    def _reopen_and_add(self, text: str, captured_at: float) -> str:
        fixture = SyntheticStore.__new__(SyntheticStore)
        fixture.root = self.root
        fixture.frames = sqlite3.connect(self.root / "frames.sqlite")
        fixture.text = sqlite3.connect(self.root / "text_cache.sqlite")
        try:
            return fixture.add_frame(text, captured_at)
        finally:
            fixture.close()
            self.before = self._snapshot()


def _open_wal(path: Path) -> sqlite3.Connection:
    connection = sqlite3.connect(path)
    connection.execute("PRAGMA journal_mode=WAL")
    connection.setconfig(sqlite3.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, True)
    connection.execute("PRAGMA wal_autocheckpoint=0")
    return connection


def _durable_bytes(root: Path) -> dict[str, bytes]:
    saved = {}
    for name in ("frames.sqlite", "frames.sqlite-wal", "text_cache.sqlite", "text_cache.sqlite-wal"):
        path = root / name
        if path.is_file() and not path.is_symlink():
            saved[name] = path.read_bytes()
    return saved


def _call(name: str, arguments: dict) -> dict:
    return {
        "jsonrpc": "2.0",
        "id": name,
        "method": "tools/call",
        "params": {"name": name, "arguments": arguments},
    }


if __name__ == "__main__":
    unittest.main()
