"""Checks for Scripts/justnow-mcp.py against a synthetic store in a temporary directory."""

import importlib.util
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "justnow-mcp.py"
spec = importlib.util.spec_from_file_location("justnow_mcp", SCRIPT)
mcp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mcp)

SECRET_FILENAME = "SECRET-FILENAME.jpg"


class JustNowMCPTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / "JustNow store"
        self.root.mkdir()
        os.environ["JUSTNOW_STORAGE_DIRECTORY"] = str(self.root)
        self.addCleanup(os.environ.pop, "JUSTNOW_STORAGE_DIRECTORY")

        # Like the app, the writers use WAL and stay open while the server reads.
        self.frames = sqlite3.connect(self.root / "frames.sqlite")
        self.text = sqlite3.connect(self.root / "text_cache.sqlite")
        self.addCleanup(self.frames.close)
        self.addCleanup(self.text.close)
        for writer in (self.frames, self.text):
            writer.execute("PRAGMA journal_mode=WAL")
        self.frames.execute(
            "CREATE TABLE frames (id TEXT, captured_at REAL, filename TEXT, display_name TEXT)"
        )
        self.text.executescript(
            """
            CREATE TABLE frame_text (frame_id TEXT PRIMARY KEY, timestamp REAL NOT NULL, text TEXT NOT NULL);
            CREATE VIRTUAL TABLE frame_text_fts USING fts5(
                frame_id UNINDEXED, text, tokenize = 'unicode61 remove_diacritics 2'
            );
            CREATE INDEX idx_frame_text_timestamp ON frame_text(timestamp DESC);
            """
        )

    def add(self, capture_id, captured_at, text):
        self.frames.execute(
            "INSERT INTO frames VALUES (?, ?, ?, ?)",
            (capture_id, captured_at, SECRET_FILENAME, "Synthetic Display"),
        )
        self.text.execute("INSERT INTO frame_text VALUES (?, ?, ?)", (capture_id, captured_at, text))
        self.text.execute("INSERT INTO frame_text_fts VALUES (?, ?)", (capture_id, text))
        self.frames.commit()
        self.text.commit()

    def call(self, name, **arguments):
        result = mcp.call_tool({"name": name, "arguments": arguments})
        text = result["content"][0]["text"]
        self.assertNotIn(SECRET_FILENAME, text)
        self.assertNotIn(str(self.root), text)
        return None if result["isError"] else json.loads(text)

    def search(self, query, **arguments):
        found = self.call("search_screen_history", query=query, **arguments)
        return [match["captureId"] for match in found["matches"]]

    def test_search_is_bounded_and_newest_first(self):
        for index in range(2000):
            self.add(f"OLD-{index}", 1_000 + index, f"common older {index}")
        for index in range(5):
            self.add(f"HIT-{index}", 5_000 + index, f"common 新東京駅 hit {index}")
        for index in range(30):
            self.add(f"NEW-{index}", 9_000 + index, f"common newer {index}")
        self.add("CAFE", 9_500, "Café menu with a longer line of synthetic text")

        self.assertEqual(self.search("cafe MENU"), ["CAFE"])
        self.assertEqual(self.search("東京"), [f"HIT-{index}" for index in (4, 3, 2, 1, 0)])
        self.assertEqual(self.search("common 東京", limit=3), ["HIT-4", "HIT-3", "HIT-2"])
        self.assertEqual(
            self.search("common", limit=1000), [f"NEW-{index}" for index in range(29, 9, -1)]
        )
        self.assertEqual(self.search('"quoted" OR ...'), [])
        self.assertIsNone(self.call("search_screen_history", query="   "))

        match = self.call("search_screen_history", query="synthetic")["matches"][0]
        self.assertEqual(match["capturedAt"], "1970-01-01T02:38:20Z")
        self.assertIn("synthetic text", match["snippet"])

    def test_list_and_read_return_metadata_and_one_capped_text(self):
        for index in range(60):
            self.add(f"ID-{index}", 1_000 + index, f"text {index}")
        self.add("LONG", 5_000, "x" * 40_000)

        captures = self.call("list_recent_captures", limit=1000)["captures"]
        self.assertEqual(len(captures), 50)
        self.assertEqual(
            captures[0],
            {"captureId": "LONG", "capturedAt": "1970-01-01T01:23:20Z", "displayName": "Synthetic Display"},
        )

        self.assertEqual(self.call("read_capture_text", capture_id="id-7")["text"], "text 7")
        long_text = self.call("read_capture_text", capture_id="LONG")
        self.assertEqual(len(long_text["text"]), 32_000)
        self.assertTrue(long_text["truncated"])
        self.assertIsNone(self.call("read_capture_text", capture_id="MISSING")["text"])

    def test_reads_a_database_the_app_holds_open_with_an_empty_wal(self):
        self.add("BEFORE", 1_000, "walcheck before")
        self.text.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        database = self.root / "text_cache.sqlite"
        self.assertEqual(Path(f"{database}-wal").stat().st_size, 0)
        self.add("AFTER", 2_000, "walcheck after")
        before = database.read_bytes()

        # The newer row exists only in the WAL. An immutable reader would miss it.
        self.assertEqual(self.search("walcheck"), ["AFTER", "BEFORE"])
        self.assertEqual(database.read_bytes(), before)

    def test_status_reports_unknown_for_missing_or_malformed_values(self):
        status_file = self.root / "agent-status.json"
        self.addCleanup(setattr, mcp, "app_running", mcp.app_running)
        mcp.app_running = lambda: True
        self.assertEqual(self.call("get_app_status")["recording"], "unknown")

        status_file.write_text(
            json.dumps({"recording": True, "screenRecordingPermission": False, "captureStatus": "active"})
        )
        status = self.call("get_app_status")
        self.assertEqual(
            (status["recording"], status["screenRecordingPermission"], status["captureStatus"]),
            ("on", "notGranted", "active"),
        )

        status_file.write_text(
            json.dumps({"recording": ["on"], "screenRecordingPermission": {"granted": 1}, "captureStatus": 7})
        )
        status = self.call("get_app_status")
        self.assertEqual(
            (status["recording"], status["screenRecordingPermission"], status["captureStatus"]),
            ("unknown", "unknown", None),
        )

        mcp.app_running = lambda: False
        status_file.write_text(json.dumps({"recording": True}))
        self.assertEqual(self.call("get_app_status")["recording"], "off")

    def test_stdio_session_survives_bad_requests(self):
        (self.root / "agent-status.json").write_text('{"recording": ["on"]}')
        self.add("ONE", 1_000, "stdio text")
        def call(name, **arguments):
            return {"name": name, "arguments": arguments}

        requests = [
            (1, "initialize", {"protocolVersion": "2025-06-18"}),
            (None, "notifications/initialized", None),
            (2, "tools/list", None),
            (3, "tools/call", ["not", "an", "object"]),
            (4, "tools/call", call("export_images")),
            (5, "tools/call", call("search_screen_history", query="stdio", path="/tmp")),
            (6, "tools/call", call("get_app_status")),
            (7, "resources/list", None),
            (8, "initialize", 5),
            (9, "tools/call", call("search_screen_history", query="stdio")),
        ]
        lines = []
        for identifier, method, params in requests:
            message = {"jsonrpc": "2.0", "method": method}
            if identifier is not None:
                message["id"] = identifier
            if params is not None:
                message["params"] = params
            lines.append(json.dumps(message))
        lines.insert(3, "this is not json")
        completed = subprocess.run(
            [sys.executable, str(SCRIPT)],
            input="\n".join(lines) + "\n",
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        replies = [json.loads(line) for line in completed.stdout.splitlines()]
        self.assertEqual([reply["id"] for reply in replies], [1, 2, None, 3, 4, 5, 6, 7, 8, 9])
        self.assertEqual(
            [tool["name"] for tool in replies[1]["result"]["tools"]],
            ["search_screen_history", "list_recent_captures", "read_capture_text", "get_app_status"],
        )
        for bad in replies[3:6]:
            self.assertTrue(bad["result"]["isError"])
        self.assertIn("unknown", replies[6]["result"]["content"][0]["text"])
        self.assertEqual(replies[7]["error"]["code"], -32601)
        self.assertIn("error", replies[2])
        self.assertIn("error", replies[8])
        self.assertIn("stdio text", replies[9]["result"]["content"][0]["text"])

    def test_missing_store_is_an_error_and_is_not_created(self):
        missing = self.root / "never-launched"
        os.environ["JUSTNOW_STORAGE_DIRECTORY"] = str(missing)
        self.assertIsNone(self.call("search_screen_history", query="anything"))
        self.assertIsNone(self.call("list_recent_captures"))
        self.assertFalse(missing.exists())


if __name__ == "__main__":
    unittest.main()
