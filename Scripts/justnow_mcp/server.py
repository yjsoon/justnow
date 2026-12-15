"""Stdio MCP server for one local JustNow store.

Speak newline-delimited JSON-RPC on stdin/stdout. Diagnostics stay on stderr
and never include recognized text, image bytes, or store paths.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from collections.abc import Callable
from pathlib import Path
from typing import Any

from justnow_mcp.store import (
    MAX_LIST_LIMIT,
    MAX_SEARCH_LIMIT,
    HistoryStore,
    StoreError,
    _parse_time,
    default_storage_directory,
)

SERVER_NAME = "justnow"
SERVER_VERSION = "1.0.0"
PROTOCOL_VERSION = "2025-06-18"

TOOLS = [
    {
        "name": "search_screen_history",
        "description": (
            "Search recognized text in recent JustNow screen history. "
            "Returns capture ids, times, display names, and short snippets. "
            "Does not return images, filenames, or file paths."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {
                    "type": "string",
                    "description": "Words to find in recognized screen text.",
                },
                "limit": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": MAX_SEARCH_LIMIT,
                    "description": "Maximum matches. Defaults to 10.",
                },
                "since": {
                    "type": "string",
                    "description": "Optional ISO-8601 timestamp. Only later captures are searched.",
                },
            },
            "required": ["query"],
            "additionalProperties": False,
        },
    },
    {
        "name": "list_recent_captures",
        "description": (
            "List recent JustNow captures as metadata: id, time, display, and "
            "file size. Does not return images, filenames, or file paths."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": MAX_LIST_LIMIT,
                    "description": "Maximum captures. Defaults to 20.",
                }
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "read_capture_text",
        "description": "Read the recognized text stored for one JustNow capture id.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "capture_id": {
                    "type": "string",
                    "description": "Capture UUID returned by search or list.",
                }
            },
            "required": ["capture_id"],
            "additionalProperties": False,
        },
    },
    {
        "name": "get_app_status",
        "description": (
            "Report whether JustNow is recording and whether Screen Recording "
            "permission was granted. Does not return images or history text."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
]


class JustNowServer:
    def __init__(
        self,
        storage_directory: Path | None = None,
        app_running: Callable[[], bool | None] | None = None,
    ):
        directory = storage_directory or _directory_from_environment()
        self.store = HistoryStore(directory)
        self.app_running = app_running or justnow_process_running

    def handle(self, message: dict[str, Any]) -> dict[str, Any] | None:
        if message.get("jsonrpc") != "2.0" or not isinstance(message.get("method"), str):
            return _error(message.get("id"), -32600, "Invalid request")
        method = message["method"]
        request_id = message.get("id")
        if request_id is None and method not in {
            "notifications/initialized",
            "initialized",
            "notifications/cancelled",
        }:
            return None
        try:
            if method in {"notifications/initialized", "initialized", "notifications/cancelled"}:
                return None
            if method == "initialize":
                result = self._initialize(message.get("params") or {})
            elif method == "ping":
                result = {}
            elif method == "tools/list":
                result = {"tools": TOOLS}
            elif method == "tools/call":
                result = self._call_tool(message.get("params") or {})
            else:
                return _error(request_id, -32601, "Method not found")
        except StoreError as error:
            result = _tool_error(str(error))
            if method != "tools/call":
                return _error(request_id, -32000, str(error))
        return {"jsonrpc": "2.0", "id": request_id, "result": result}

    def _initialize(self, params: dict[str, Any]) -> dict[str, Any]:
        client_version = params.get("protocolVersion")
        version = client_version if isinstance(client_version, str) and client_version else PROTOCOL_VERSION
        return {
            "protocolVersion": version,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
        }

    def _call_tool(self, params: dict[str, Any]) -> dict[str, Any]:
        name = params.get("name")
        arguments = params.get("arguments") or {}
        if not isinstance(arguments, dict):
            return _tool_error("Tool arguments must be an object")
        try:
            if name == "search_screen_history":
                payload = self._search(arguments)
            elif name == "list_recent_captures":
                payload = self._list(arguments)
            elif name == "read_capture_text":
                payload = self._read(arguments)
            elif name == "get_app_status":
                payload = self._status(arguments)
            else:
                return _tool_error("Unknown tool")
        except StoreError as error:
            return _tool_error(str(error))
        return _tool_result(payload)

    def _search(self, arguments: dict[str, Any]) -> dict[str, Any]:
        _reject_unknown(arguments, {"query", "limit", "since"})
        query = arguments.get("query")
        if not isinstance(query, str):
            raise StoreError("query is required")
        limit = arguments.get("limit", 10)
        since = arguments.get("since")
        since_epoch = None
        if since is not None:
            if not isinstance(since, str):
                raise StoreError("since must be an ISO-8601 timestamp")
            since_epoch = _parse_time(since)
            if since_epoch is None:
                raise StoreError("since must be an ISO-8601 timestamp")
        return self.store.search(query, limit, since_epoch)

    def _list(self, arguments: dict[str, Any]) -> dict[str, Any]:
        _reject_unknown(arguments, {"limit"})
        return self.store.list_recent(arguments.get("limit", 20))

    def _read(self, arguments: dict[str, Any]) -> dict[str, Any]:
        _reject_unknown(arguments, {"capture_id"})
        capture_id = arguments.get("capture_id")
        if not isinstance(capture_id, str):
            raise StoreError("capture_id must be a UUID")
        return self.store.read_text(capture_id)

    def _status(self, arguments: dict[str, Any]) -> dict[str, Any]:
        _reject_unknown(arguments, set())
        try:
            running = self.app_running()
        except Exception:
            running = None
        return self.store.status(running)


def justnow_process_running() -> bool | None:
    try:
        completed = subprocess.run(
            ["pgrep", "-x", "JustNow"],
            capture_output=True,
            timeout=2,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if completed.returncode == 0:
        return True
    if completed.returncode == 1:
        return False
    return None


def _directory_from_environment() -> Path:
    override = os.environ.get("JUSTNOW_STORAGE_DIRECTORY")
    if override:
        return Path(override)
    return default_storage_directory()


def _reject_unknown(arguments: dict[str, Any], allowed: set[str]) -> None:
    unknown = set(arguments) - allowed
    if unknown:
        raise StoreError("Unsupported arguments")


def _tool_result(payload: dict[str, Any]) -> dict[str, Any]:
    return {
        "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False)}],
        "isError": False,
    }


def _tool_error(message: str) -> dict[str, Any]:
    return {
        "content": [{"type": "text", "text": message}],
        "isError": True,
    }


def _error(request_id: Any, code: int, message: str) -> dict[str, Any]:
    return {
        "jsonrpc": "2.0",
        "id": request_id if _valid_id(request_id) else None,
        "error": {"code": code, "message": message},
    }


def _valid_id(request_id: Any) -> bool:
    return request_id is None or isinstance(request_id, (str, int)) and not isinstance(request_id, bool)


def serve(stdin, stdout, server: JustNowServer) -> None:
    for line in stdin:
        if not line.strip():
            continue
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            _write(stdout, _error(None, -32700, "Parse error"))
            continue
        if not isinstance(message, dict):
            _write(stdout, _error(None, -32600, "Invalid request"))
            continue
        response = server.handle(message)
        if response is not None:
            _write(stdout, response)


def _write(stdout, message: dict[str, Any]) -> None:
    stdout.write(json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n")
    stdout.flush()


def main() -> None:
    serve(sys.stdin, sys.stdout, JustNowServer())
