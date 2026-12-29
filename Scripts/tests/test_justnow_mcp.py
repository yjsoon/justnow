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
        self.frames.executescript(
            """
            CREATE TABLE frames (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT, captured_at REAL,
                filename TEXT, file_size INTEGER, display_name TEXT
            );
            CREATE TABLE frame_spans (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT, frame_id TEXT,
                started_at REAL, observed_through_at REAL
            );
            """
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

    def add(self, capture_id, captured_at, text, last_seen_at=None):
        self.frames.execute(
            "INSERT INTO frames (id, captured_at, filename, file_size, display_name) VALUES (?, ?, ?, ?, ?)",
            (capture_id, captured_at, SECRET_FILENAME, 1234, "Synthetic Display"),
        )
        self.show(capture_id, captured_at, captured_at + 2)
        self.frames.commit()
        # JustNow stamps a capture's text with the last time the capture was seen on screen.
        self.add_text(capture_id, captured_at if last_seen_at is None else last_seen_at, text)

    def add_text(self, capture_id, last_seen_at, text):
        self.text.execute("INSERT INTO frame_text VALUES (?, ?, ?)", (capture_id, last_seen_at, text))
        self.text.execute("INSERT INTO frame_text_fts VALUES (?, ?)", (capture_id, text))
        self.text.commit()

    def show(self, capture_id, started_at, observed_through_at):
        self.frames.execute(
            "INSERT INTO frame_spans (frame_id, started_at, observed_through_at) VALUES (?, ?, ?)",
            (capture_id, started_at, observed_through_at),
        )
        self.frames.commit()

    def call(self, name, **arguments):
        """Returns the tool's payload, or its error message as a string."""
        result = mcp.call_tool({"name": name, "arguments": arguments})
        text = result["content"][0]["text"]
        self.assertNotIn(SECRET_FILENAME, text)
        self.assertNotIn(str(self.root), text)
        return text if result["isError"] else json.loads(text)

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
        self.assertEqual(self.call("search_screen_history", query="   "), "query is required")
        self.assertEqual(self.call("search_screen_history", query="x" * 201), "query is too long")
        self.assertEqual(
            self.call("search_screen_history", query="common", limit=0), "limit must be a positive integer"
        )

        match = self.call("search_screen_history", query="synthetic")["matches"][0]
        self.assertEqual(match["capturedAt"], "1970-01-01T02:38:20Z")
        self.assertEqual(match["displayName"], "Synthetic Display")
        self.assertIn("synthetic text", match["snippet"])

        # A read that outlasts JustNow's wait for readers is cut off, so it cannot
        # keep a cleared history's text on disk.
        self.addCleanup(setattr, mcp, "MAX_READ_SECONDS", mcp.MAX_READ_SECONDS)
        mcp.MAX_READ_SECONDS = 0
        self.assertEqual(self.call("search_screen_history", query="common"), mcp.TOO_SLOW)
        self.assertEqual(self.text.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0], 0)

    def test_search_handles_punctuation_and_since(self):
        self.add("ARROW", 1_000, "x -> y pipeline")
        self.add("MARCH-1", 2_000, "Invoice March total")
        self.add("CODE", 3_000, "C++ compiler calls foo::bar()")
        self.add("SYMBOL", 4_000, "price → up")
        self.add("MARCH-2", 2_500, "Invoice due in March", last_seen_at=5_000)
        self.add("KYOTO", 500, "東京都 planning")

        self.assertEqual(self.search("->"), ["ARROW"])
        self.assertEqual(self.search("pipeline ->"), ["ARROW"])
        self.assertEqual(self.search("Invoice - March"), ["MARCH-2", "MARCH-1"])
        self.assertEqual(self.search("c++"), ["CODE"])
        self.assertEqual(self.search("foo::bar"), ["CODE"])
        self.assertEqual(self.search("→"), ["SYMBOL"])
        # Punctuation next to a word the index cannot split is ignored too.
        self.assertEqual(self.search("京都 planning"), ["KYOTO"])
        self.assertEqual(self.search("京都, planning"), ["KYOTO"])
        self.assertEqual(self.search("「京都」 planning"), ["KYOTO"])
        self.assertIn("x -> y", self.call("search_screen_history", query="->")["matches"][0]["snippet"])
        # MARCH-2 was captured before SYMBOL and was last on screen after it.
        newest = self.call("search_screen_history", query="invoice")["matches"][0]
        self.assertEqual(
            (newest["captureId"], newest["capturedAt"], newest["lastSeenAt"]),
            ("MARCH-2", "1970-01-01T00:41:40Z", "1970-01-01T01:23:20Z"),
        )
        self.assertEqual(
            self.call("read_capture_text", capture_id="MARCH-2")["capturedAt"], "1970-01-01T00:41:40Z"
        )

        self.assertEqual(self.search("invoice", since="1970-01-01T01:23:20Z"), ["MARCH-2"])
        self.assertEqual(self.search("invoice", since="1970-01-01T09:23:21+08:00"), [])
        self.assertEqual(self.search("invoice", since="1970-01-01T00:00:00Z"), ["MARCH-2", "MARCH-1"])
        self.assertEqual(self.search("->", since="1970-01-01T00:30:00Z"), [])
        for unusable in ("yesterday", "1970-01-01T01:23:20", 5000):
            self.assertIn("since must be", self.call("search_screen_history", query="invoice", since=unusable))

    def test_list_and_read_return_metadata_and_one_capped_text(self):
        for index in range(60):
            self.add(f"ID-{index}", 1_000 + index, f"text {index}")
        self.add("LONG", 5_000, "x" * 40_000)
        self.show("LONG", 6_000, 6_060)  # on screen a second time

        captures = self.call("list_recent_captures", limit=1000)["captures"]
        self.assertEqual(len(captures), 50)
        self.assertEqual(
            captures[0],
            {
                "captureId": "LONG",
                "capturedAt": "1970-01-01T01:23:20Z",
                "displayName": "Synthetic Display",
                "fileSize": 1234,
                "visibleFrom": "1970-01-01T01:40:00Z",
                "visibleThrough": "1970-01-01T01:41:00Z",
            },
        )

        self.assertEqual(self.call("read_capture_text", capture_id="id-7")["text"], "text 7")
        long_text = self.call("read_capture_text", capture_id="LONG")
        self.assertEqual(len(long_text["text"]), 32_000)
        self.assertTrue(long_text["truncated"])
        self.assertEqual(
            self.call("read_capture_text", capture_id="MISSING"),
            "No recognized text is stored for that capture",
        )

    def test_text_of_a_capture_that_left_the_history_is_not_returned(self):
        # JustNow can leave text behind for a capture it has dropped, and hides it itself.
        self.add("KEPT", 1_000, "leftover kept ->")
        self.add("DROPPED", 2_000, "leftover dropped 東京 ->")
        self.add_text("NEVER-STORED", 3_000, "leftover never stored 東京 ->")
        self.frames.execute("DELETE FROM frame_spans WHERE frame_id = 'DROPPED'")
        self.frames.execute("DELETE FROM frames WHERE id = 'DROPPED'")
        self.frames.commit()

        self.assertEqual(self.search("leftover"), ["KEPT"])
        self.assertEqual(self.search("leftover 東京"), [])
        self.assertEqual(self.search("->"), ["KEPT"])
        self.assertEqual(self.search("leftover", since="1970-01-01T00:00:00Z"), ["KEPT"])
        for gone in ("DROPPED", "NEVER-STORED"):
            self.assertEqual(
                self.call("read_capture_text", capture_id=gone),
                "No recognized text is stored for that capture",
            )
        self.assertEqual(self.call("read_capture_text", capture_id="KEPT")["text"], "leftover kept ->")

        # Without frames.sqlite nothing says which captures remain, so no text is returned.
        self.frames.close()
        (self.root / "frames.sqlite").unlink()
        self.assertEqual(
            self.call("search_screen_history", query="leftover"),
            "JustNow history database is not available",
        )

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
        self.addCleanup(setattr, mcp, "running_pids", mcp.running_pids)
        mcp.running_pids = lambda: {4242}
        status = self.call("get_app_status")
        self.assertEqual(status["recording"], "unknown")
        self.assertIn("has not published", status["detail"])

        published = {
            "processIdentifier": 4242,
            "recording": True,
            "screenRecordingPermission": False,
            "captureStatus": "starting",
            "appVersion": "9.8.7",
        }
        status_file.write_text(json.dumps(published))
        status = self.call("get_app_status")
        self.assertEqual(
            (status["recording"], status["screenRecordingPermission"], status["captureStatus"]),
            ("on", "notGranted", "starting"),
        )
        self.assertEqual(status["appVersion"], "9.8.7")
        self.assertNotIn("detail", status)

        # A snapshot another launch left says nothing about the JustNow running now.
        for earlier in (4241, None, [4242], True):
            status_file.write_text(json.dumps({**published, "processIdentifier": earlier}))
            status = self.call("get_app_status")
            self.assertEqual(
                (status["appRunning"], status["recording"], status["screenRecordingPermission"]),
                (True, "unknown", "unknown"),
            )
            self.assertIsNone(status["appVersion"])
            self.assertIn("has not published", status["detail"])

        status_file.write_text(
            json.dumps(
                {
                    "processIdentifier": 4242,
                    "recording": ["on"],
                    "screenRecordingPermission": {"granted": 1},
                    "captureStatus": 7,
                }
            )
        )
        status = self.call("get_app_status")
        self.assertEqual(
            (status["recording"], status["screenRecordingPermission"], status["captureStatus"]),
            ("unknown", "unknown", None),
        )

        mcp.running_pids = lambda: set()
        status_file.write_text(json.dumps(published))
        status = self.call("get_app_status")
        self.assertEqual((status["recording"], status["appVersion"]), ("off", "9.8.7"))
        self.assertIn("JustNow is not running, so recording is off.", status["detail"])

    def test_stdio_session_survives_bad_requests(self):
        (self.root / "agent-status.json").write_text('{"recording": ["on"]}')
        self.add("ONE", 1_000, "stdio text 東京")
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
            (9, "tools/call", call("search_screen_history", query="stdio", since="1970-01-01T00:00:00Z")),
            (10, "tools/call", call("search_screen_history", query="東京")),
            (11, "initialize", {"protocolVersion": "1999-01-01"}),
        ]
        lines = []
        for identifier, method, params in requests:
            message = {"jsonrpc": "2.0", "method": method}
            if identifier is not None:
                message["id"] = identifier
            if params is not None:
                message["params"] = params
            lines.append(message)
        lines = [json.dumps(line, ensure_ascii=False).encode("utf-8") for line in lines]
        lines.insert(3, b"this is not json, nor UTF-8: \xff")
        # JSON, but neither a request nor a notification.
        lines += [b"[]", b"{}", b'"note"']
        # The client's locale is not UTF-8. MCP messages still are.
        completed = subprocess.run(
            [sys.executable, str(SCRIPT)],
            input=b"\n".join(lines) + b"\n",
            capture_output=True,
            timeout=30,
            env={**os.environ, "PYTHONIOENCODING": "latin-1"},
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        replies = [json.loads(line) for line in completed.stdout.splitlines()]
        self.assertEqual(
            [reply["id"] for reply in replies], [1, 2, None, 3, 4, 5, 6, 7, 8, 9, 10, 11, None, None, None]
        )
        self.assertEqual(replies[0]["result"]["protocolVersion"], "2025-06-18")
        self.assertEqual(replies[11]["result"]["protocolVersion"], mcp.PROTOCOL_VERSIONS[0])
        self.assertEqual([bad["error"]["code"] for bad in replies[12:]], [-32600] * 3)
        self.assertEqual(
            [tool["name"] for tool in replies[1]["result"]["tools"]],
            ["search_screen_history", "list_recent_captures", "read_capture_text", "get_app_status"],
        )
        self.assertEqual(
            [bad["result"]["content"][0]["text"] for bad in replies[3:6]],
            ["Unknown tool", "Unknown tool", "Unsupported arguments"],
        )
        self.assertIn("unknown", replies[6]["result"]["content"][0]["text"])
        self.assertEqual(replies[7]["error"]["code"], -32601)
        self.assertIn("error", replies[2])
        self.assertIn("error", replies[8])
        for found in replies[9:11]:
            self.assertIn("stdio text 東京", found["result"]["content"][0]["text"])

    def test_missing_store_is_an_error_and_is_not_created(self):
        missing = self.root / "never-launched"
        os.environ["JUSTNOW_STORAGE_DIRECTORY"] = str(missing)
        unavailable = "JustNow history database is not available"
        self.assertEqual(self.call("search_screen_history", query="anything"), unavailable)
        self.assertEqual(self.call("list_recent_captures"), unavailable)
        self.assertFalse(missing.exists())


if __name__ == "__main__":
    unittest.main()
