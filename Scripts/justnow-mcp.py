#!/usr/bin/env python3
"""Local stdio MCP server for JustNow.

Reads the history store on this Mac and returns recognized screen text and
capture metadata to the MCP client. It never returns images, file paths, or
database files. See Docs/local-development.md, "Local agent access".
"""

import json
import os
import sqlite3
import subprocess
import sys
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path

MAX_SEARCH = 20
MAX_LIST = 50
MAX_TEXT = 32_000
# The unary plus keeps SQLite walking the timestamp index newest-first, so it
# stops at the limit instead of visiting every frame a common word matches.
INDEX_MATCH = "+frame_id IN (SELECT frame_id FROM frame_text_fts WHERE frame_text_fts MATCH ?)"


def store_directory():
    override = os.environ.get("JUSTNOW_STORAGE_DIRECTORY")  # tests only
    return Path(override) if override else Path.home() / "Library/Application Support/JustNow"


def connect(name):
    # Read-only, never immutable: JustNow may hold the database open, and only
    # SQLite's locking keeps a read from racing its checkpoint or VACUUM.
    uri = (store_directory() / name).absolute().as_uri() + "?mode=ro"
    return closing(sqlite3.connect(uri, uri=True, timeout=2))


def iso(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def search_screen_history(query, limit=10):
    words = query.split()
    where, values = [], []
    for word in words:
        phrase = '"' + word.replace('"', '""') + '"*'
        if word.isascii():
            where.append(INDEX_MATCH)
            values.append(phrase)
        else:
            # The index does not split CJK text into words, so also accept a substring.
            where.append(f"(instr(text, ?) > 0 OR {INDEX_MATCH})")
            values += [word, phrase]
    if not where:
        raise ValueError("query is empty")
    sql = (
        "SELECT frame_id, timestamp, text FROM frame_text WHERE "
        + " AND ".join(where)
        + " ORDER BY timestamp DESC LIMIT ?"
    )
    with connect("text_cache.sqlite") as database:
        rows = database.execute(sql, values + [min(max(int(limit), 1), MAX_SEARCH)]).fetchall()
    matches = []
    for capture_id, timestamp, text in rows:
        start = max(text.lower().find(words[0].lower()) - 80, 0)
        snippet = " ".join(text[start : start + 240].split())
        matches.append({"captureId": capture_id, "capturedAt": iso(timestamp), "snippet": snippet})
    return {"matches": matches}


def list_recent_captures(limit=20):
    with connect("frames.sqlite") as database:
        rows = database.execute(
            "SELECT id, captured_at, display_name FROM frames ORDER BY captured_at DESC LIMIT ?",
            [min(max(int(limit), 1), MAX_LIST)],
        ).fetchall()
    return {
        "captures": [
            {"captureId": capture_id, "capturedAt": iso(captured_at), "displayName": display}
            for capture_id, captured_at, display in rows
        ]
    }


def read_capture_text(capture_id):
    capture_id = capture_id.upper()
    with connect("text_cache.sqlite") as database:
        row = database.execute(
            "SELECT timestamp, text FROM frame_text WHERE frame_id = ?", [capture_id]
        ).fetchone()
    if row is None:
        return {"captureId": capture_id, "text": None}
    return {
        "captureId": capture_id,
        "capturedAt": iso(row[0]),
        "text": row[1][:MAX_TEXT],
        "truncated": len(row[1]) > MAX_TEXT,
    }


def app_running():
    return subprocess.run(["pgrep", "-x", "JustNow"], capture_output=True).returncode == 0


def get_app_status():
    try:
        published = json.loads((store_directory() / "agent-status.json").read_text("utf-8"))
    except (OSError, ValueError):
        published = None
    if not isinstance(published, dict):
        published = {}

    def flag(key, yes, no):
        # Anything but a JSON boolean is unknown.
        value = published.get(key)
        return yes if value is True else no if value is False else "unknown"

    def text(key):
        value = published.get(key)
        return value[:40] if isinstance(value, str) else None

    running = app_running()
    return {
        "appRunning": running,
        "recording": flag("recording", "on", "off") if running else "off",
        "screenRecordingPermission": flag("screenRecordingPermission", "granted", "notGranted"),
        "captureStatus": text("captureStatus"),
        "statusPublishedAt": text("updatedAt"),
    }


QUERY = {"type": "string", "description": "Words that were on screen."}
LIMIT = {"type": "integer", "minimum": 1}
CAPTURE_ID = {"type": "string", "description": "A captureId from search or list."}
TOOLS = {
    "search_screen_history": (
        search_screen_history,
        "Search recognized text in JustNow screen history, newest first. "
        "Returns capture ids, times, and short text snippets.",
        {"query": QUERY, "limit": LIMIT},
        ["query"],
    ),
    "list_recent_captures": (
        list_recent_captures,
        "List the most recent stored JustNow captures as id, time, and display name.",
        {"limit": LIMIT},
        [],
    ),
    "read_capture_text": (
        read_capture_text,
        "Read the recognized text stored for one JustNow capture.",
        {"capture_id": CAPTURE_ID},
        ["capture_id"],
    ),
    "get_app_status": (
        get_app_status,
        "Report whether JustNow is recording and has Screen Recording permission.",
        {},
        [],
    ),
}


def list_tools(_params):
    return {
        "tools": [
            {
                "name": name,
                "description": description,
                "inputSchema": {
                    "type": "object",
                    "properties": properties,
                    "required": required,
                    "additionalProperties": False,
                },
            }
            for name, (_function, description, properties, required) in TOOLS.items()
        ]
    }


def call_tool(params):
    # Error text is fixed: an exception message could quote a path or screen text.
    try:
        payload = TOOLS[params["name"]][0](**params.get("arguments", {}))
        text, failed = json.dumps(payload, ensure_ascii=False), False
    except sqlite3.Error:
        text, failed = "JustNow history could not be read", True
    except Exception:
        text, failed = "Invalid tool call", True
    return {"content": [{"type": "text", "text": text}], "isError": failed}


def initialize(params):
    return {
        "protocolVersion": params.get("protocolVersion", "2025-06-18"),
        "capabilities": {"tools": {}},
        "serverInfo": {"name": "justnow", "version": "1"},
    }


METHODS = {
    "initialize": initialize,
    "ping": lambda _params: {},
    "tools/list": list_tools,
    "tools/call": call_tool,
}


def main():
    for line in sys.stdin:
        if not line.strip():
            continue
        reply = {"jsonrpc": "2.0", "id": None}
        try:
            message = json.loads(line)
            if "id" not in message:
                continue  # a notification
            reply["id"] = message["id"]
            if message.get("method") in METHODS:
                reply["result"] = METHODS[message["method"]](message.get("params", {}))
            else:
                reply["error"] = {"code": -32601, "message": "Method not found"}
        except Exception:
            # One bad message must not end the session.
            reply["error"] = {"code": -32600, "message": "Invalid request"}
        print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    main()
