#!/usr/bin/env python3
"""Local stdio MCP server for JustNow.

Reads the history store on this Mac and returns recognized screen text and
capture metadata to the MCP client. It never returns images, file paths, or
database files. See Docs/local-development.md, "Local agent access".
"""

import json
import os
import re
import sqlite3
import subprocess
import sys
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path

MAX_SEARCH = 20
MAX_LIST = 50
MAX_TEXT = 32_000
MAX_QUERY = 200
LETTER_OR_DIGIT = re.compile(r"[^\W_]")
# The unary plus keeps SQLite walking the timestamp index newest-first, so it
# stops at the limit instead of visiting every frame a common word matches.
INDEX_MATCH = "+frame_id IN (SELECT frame_id FROM frame_text_fts WHERE frame_text_fts MATCH ?)"


class ToolError(Exception):
    """Its message goes to the client, so it must never quote a path or screen text."""


def store_directory():
    override = os.environ.get("JUSTNOW_STORAGE_DIRECTORY")  # tests only
    return Path(override) if override else Path.home() / "Library/Application Support/JustNow"


def connect(name):
    # Read-only, never immutable: JustNow may hold the database open, and only
    # SQLite's locking keeps a read from racing its checkpoint or VACUUM.
    path = store_directory() / name
    if not path.is_file():
        raise ToolError("JustNow history database is not available")
    return closing(sqlite3.connect(path.absolute().as_uri() + "?mode=ro", uri=True, timeout=2))


def iso(epoch):
    if epoch is None:
        return None
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_since(since):
    try:
        parsed = datetime.fromisoformat(since[:-1] + "+00:00" if since.endswith("Z") else since)
        if parsed.tzinfo is not None:
            return parsed.timestamp()
    except (AttributeError, ValueError):
        pass
    raise ToolError("since must be an ISO-8601 time with a zone, such as 2026-01-31T09:00:00Z")


def bounded(limit, maximum):
    if type(limit) is not int or limit < 1:
        raise ToolError("limit must be a positive integer")
    return min(limit, maximum)


def search_screen_history(query=None, limit=10, since=None):
    if not isinstance(query, str) or not query.strip():
        raise ToolError("query is required")
    query = query.strip()
    if len(query) > MAX_QUERY:
        raise ToolError("query is too long")
    where, values = [], []
    if since is not None:
        where.append("timestamp >= ?")
        values.append(parse_since(since))
    # A word of only punctuation can never match the index, so it is left out.
    words = [word for word in query.split() if LETTER_OR_DIGIT.search(word)]
    if not words:
        # Nothing but punctuation, such as "->": find the query as written.
        where.append("instr(text, ?) > 0")
        values.append(query)
    for word in words:
        phrase = '"' + word.replace('"', '""') + '"*'
        if word.isascii():
            where.append(INDEX_MATCH)
            values.append(phrase)
        else:
            # The index does not split CJK text into words, so also accept a substring.
            where.append(f"(instr(text, ?) > 0 OR {INDEX_MATCH})")
            values += [word, phrase]
    sql = (
        "SELECT frame_id, timestamp, text FROM frame_text WHERE "
        + " AND ".join(where)
        + " ORDER BY timestamp DESC LIMIT ?"
    )
    with connect("text_cache.sqlite") as database:
        rows = database.execute(sql, values + [bounded(limit, MAX_SEARCH)]).fetchall()
    display_names = {}
    if rows:
        marks = ", ".join("?" * len(rows))
        with connect("frames.sqlite") as database:
            display_names = dict(
                database.execute(
                    f"SELECT id, display_name FROM frames WHERE id IN ({marks})",
                    [row[0] for row in rows],
                )
            )
    needle = (words or [query])[0].lower()
    matches = []
    for capture_id, timestamp, text in rows:
        start = max(text.lower().find(needle) - 80, 0)
        matches.append(
            {
                "captureId": capture_id,
                "capturedAt": iso(timestamp),
                "displayName": display_names.get(capture_id),
                "snippet": " ".join(text[start : start + 240].split()),
            }
        )
    return {"matches": matches}


def list_recent_captures(limit=20):
    # A capture shown more than once has several spans; report the latest.
    sql = """
        SELECT frames.id, frames.captured_at, frames.display_name, frames.file_size,
               spans.started_at, spans.observed_through_at
        FROM frames
        LEFT JOIN frame_spans AS spans ON spans.sequence = (
            SELECT sequence FROM frame_spans WHERE frame_id = frames.id
            ORDER BY observed_through_at DESC, sequence DESC LIMIT 1
        )
        ORDER BY frames.captured_at DESC LIMIT ?
    """
    with connect("frames.sqlite") as database:
        rows = database.execute(sql, [bounded(limit, MAX_LIST)]).fetchall()
    return {
        "captures": [
            {
                "captureId": capture_id,
                "capturedAt": iso(captured_at),
                "displayName": display_name,
                "fileSize": file_size,
                "visibleFrom": iso(visible_from),
                "visibleThrough": iso(visible_through),
            }
            for capture_id, captured_at, display_name, file_size, visible_from, visible_through in rows
        ]
    }


def read_capture_text(capture_id=None):
    if not isinstance(capture_id, str):
        raise ToolError("capture_id is required")
    capture_id = capture_id.upper()
    with connect("text_cache.sqlite") as database:
        row = database.execute(
            "SELECT timestamp, text FROM frame_text WHERE frame_id = ?", [capture_id]
        ).fetchone()
    if row is None:
        raise ToolError("No recognized text is stored for that capture")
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
    status = {
        "appRunning": running,
        "recording": flag("recording", "on", "off") if running else "off",
        "screenRecordingPermission": flag("screenRecordingPermission", "granted", "notGranted"),
        "captureStatus": text("captureStatus"),
        "statusPublishedAt": text("updatedAt"),
        "appVersion": text("appVersion"),
        "appBuild": text("appBuild"),
    }
    if not published:
        status["detail"] = (
            "JustNow has not published a status snapshot. "
            "Values read from it are unknown until the app writes one."
        )
    elif not running and published.get("recording") is True:
        status["detail"] = "JustNow is not running, so recording is off."
    return status


QUERY = {"type": "string", "description": "Words that were on screen."}
LIMIT = {"type": "integer", "minimum": 1}
SINCE = {
    "type": "string",
    "description": "ISO-8601 time with a zone, such as 2026-01-31T09:00:00Z. "
    "Only captures at or after it are searched.",
}
CAPTURE_ID = {"type": "string", "description": "A captureId from search or list."}
TOOLS = {
    "search_screen_history": (
        search_screen_history,
        "Search recognized text in JustNow screen history, newest first. "
        "Returns capture ids, times, display names, and short text snippets.",
        {"query": QUERY, "limit": LIMIT, "since": SINCE},
        ["query"],
    ),
    "list_recent_captures": (
        list_recent_captures,
        "List the most recent stored JustNow captures as id, time, display name, "
        "file size, and the time range each was on screen.",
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
    try:
        if not isinstance(params, dict) or params.get("name") not in TOOLS:
            raise ToolError("Unknown tool")
        function, _description, properties, _required = TOOLS[params["name"]]
        arguments = params.get("arguments", {})
        if not isinstance(arguments, dict) or set(arguments) - set(properties):
            raise ToolError("Unsupported arguments")
        text, failed = json.dumps(function(**arguments), ensure_ascii=False), False
    except ToolError as error:
        text, failed = str(error), True
    except sqlite3.Error:
        text, failed = "JustNow history could not be read", True
    except Exception:
        # Fixed text: an unexpected exception's message could quote a path or screen text.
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
