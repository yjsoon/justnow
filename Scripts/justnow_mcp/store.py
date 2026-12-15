"""Read a JustNow store without copying images, databases, or credentials.

The on-disk layout matches the app: ``frames.sqlite`` holds capture metadata
and ``text_cache.sqlite`` holds recognized text. ``agent-status.json`` is the
no-content snapshot written by ``AgentStatusPublisher``.
"""

from __future__ import annotations

import os
import re
import sqlite3
from datetime import datetime, timezone
from pathlib import Path
from typing import Any
from urllib.parse import quote

STATUS_FILENAME = "agent-status.json"
STATUS_VERSION = 1
FRAMES_DATABASE = "frames.sqlite"
TEXT_DATABASE = "text_cache.sqlite"
MAX_SEARCH_LIMIT = 20
MAX_LIST_LIMIT = 50
MAX_TEXT_CHARACTERS = 32_000
SNIPPET_CHARACTERS = 240
MAX_QUERY_CHARACTERS = 200
MAX_STATUS_BYTES = 8_192

CAPTURE_STATUS_TOKENS = {
    "active",
    "starting",
    "resuming",
    "restarting",
    "awaitingPermission",
    "noPermission",
    "restartRequired",
    "sleeping",
    "screenOff",
    "recovering",
    "error",
    "failed",
    "stopped",
    "captureHelpNeeded",
    "screenLocked",
    "sessionInactive",
    "pausedForOverlay",
    "pausedByUser",
}
RECORDING_VALUES = {"on", "off"}
PERMISSION_VALUES = {"granted", "notGranted"}
VERSION_TEXT = re.compile(r"^[A-Za-z0-9._-]{1,32}$")
TOKEN_PATTERN = re.compile(r"[^\W_]+", re.UNICODE)


class StoreError(Exception):
    """Safe to show to an agent. Never includes paths or history text."""


def default_storage_directory(home: Path | None = None) -> Path:
    root = home if home is not None else Path.home()
    return root / "Library" / "Application Support" / "JustNow"


def tokenize(query: str) -> list[str]:
    """Match ``SearchQueryTokeniser``: lowercase, split on non-alphanumerics."""
    return [part.lower() for part in TOKEN_PATTERN.findall(query)]


def fts_query(tokens: list[str]) -> str:
    parts = []
    for token in tokens:
        escaped = token.replace('"', '""')
        parts.append(f'"{escaped}"*')
    return " AND ".join(parts)


class HistoryStore:
    def __init__(self, directory: Path):
        self.directory = directory

    def search(self, query: str, limit: int, since: float | None) -> dict[str, Any]:
        cleaned = query.strip()
        if not cleaned:
            raise StoreError("query is required")
        if len(cleaned) > MAX_QUERY_CHARACTERS:
            raise StoreError("query is too long")
        bounded = _bounded_limit(limit, MAX_SEARCH_LIMIT)
        text_db = self._database(TEXT_DATABASE)
        try:
            rows = _search_text(text_db, cleaned, bounded, since)
            metadata = self._metadata_for([row["frame_id"] for row in rows])
        finally:
            text_db.close()

        matches = []
        for row in rows:
            frame = metadata.get(row["frame_id"], {})
            excerpt, truncated = _snippet(row["text"], cleaned)
            captured_at = frame.get("capturedAt") or _iso(row["timestamp"])
            matches.append(
                {
                    "captureId": row["frame_id"],
                    "capturedAt": captured_at,
                    "displayName": frame.get("displayName"),
                    "displayId": frame.get("displayId"),
                    "durable": bool(frame),
                    "snippet": excerpt,
                    "snippetTruncated": truncated,
                }
            )
        return {"matches": matches}

    def list_recent(self, limit: int) -> dict[str, Any]:
        bounded = _bounded_limit(limit, MAX_LIST_LIMIT)
        database = self._database(FRAMES_DATABASE)
        try:
            rows = database.execute(
                """
                SELECT
                    frames.id AS id,
                    frames.captured_at AS captured_at,
                    frames.file_size AS file_size,
                    frames.display_id AS display_id,
                    frames.display_name AS display_name,
                    spans.started_at AS visible_from,
                    spans.observed_through_at AS visible_through
                FROM frames
                LEFT JOIN frame_spans AS spans
                    ON spans.sequence = (
                        SELECT sequence
                        FROM frame_spans
                        WHERE frame_id = frames.id
                        ORDER BY observed_through_at DESC, sequence DESC
                        LIMIT 1
                    )
                ORDER BY frames.captured_at DESC, frames.sequence DESC
                LIMIT ?
                """,
                (bounded,),
            ).fetchall()
        except sqlite3.Error:
            raise StoreError("Could not read JustNow capture metadata") from None
        finally:
            database.close()

        captures = [
            {
                "captureId": row["id"],
                "capturedAt": _iso(row["captured_at"]),
                "fileSize": row["file_size"],
                "displayId": row["display_id"],
                "displayName": row["display_name"],
                "visibleFrom": _iso(row["visible_from"]) if row["visible_from"] is not None else None,
                "visibleThrough": _iso(row["visible_through"]) if row["visible_through"] is not None else None,
            }
            for row in rows
        ]
        return {"captures": captures}

    def read_text(self, capture_id: str) -> dict[str, Any]:
        frame_id = _require_uuid(capture_id)
        database = self._database(TEXT_DATABASE)
        try:
            row = database.execute(
                """
                SELECT timestamp, text
                FROM frame_text
                WHERE frame_id = ?
                LIMIT 1
                """,
                (frame_id,),
            ).fetchone()
        except sqlite3.Error:
            raise StoreError("Could not read recognized text") from None
        finally:
            database.close()
        if row is None:
            raise StoreError("No recognized text is stored for that capture")
        text = row["text"]
        truncated = len(text) > MAX_TEXT_CHARACTERS
        return {
            "captureId": frame_id,
            "capturedAt": _iso(row["timestamp"]),
            "text": text[:MAX_TEXT_CHARACTERS],
            "truncated": truncated,
            "characterCount": len(text),
        }

    def status(self, app_running: bool | None) -> dict[str, Any]:
        published = _read_status(self.directory / STATUS_FILENAME)
        recording = published.get("recording")
        if app_running is False:
            recording = "off"
        result: dict[str, Any] = {
            "recording": recording or "unknown",
            "screenRecordingPermission": published.get("screenRecordingPermission") or "unknown",
            "captureStatus": published.get("captureStatus"),
            "appRunning": app_running,
            "statusPublishedAt": published.get("updatedAt"),
        }
        if published.get("appVersion"):
            result["appVersion"] = published["appVersion"]
        if published.get("appBuild"):
            result["appBuild"] = published["appBuild"]
        if not published:
            result["detail"] = (
                "JustNow has not published a status snapshot. "
                "Recording and Screen Recording permission are unknown until the app writes one."
            )
        elif app_running is False and published.get("recording") == "on":
            result["detail"] = "JustNow is not running, so recording is off."
        return result

    def _metadata_for(self, frame_ids: list[str]) -> dict[str, dict[str, Any]]:
        path = self.directory / FRAMES_DATABASE
        if not frame_ids or _is_symlink(path) or not path.is_file():
            return {}
        database = self._database(FRAMES_DATABASE)
        try:
            return _frame_metadata(database, frame_ids)
        finally:
            database.close()

    def _database(self, filename: str) -> sqlite3.Connection:
        if filename not in {FRAMES_DATABASE, TEXT_DATABASE}:
            raise StoreError("Could not read JustNow history")
        path = self.directory / filename
        if _is_symlink(self.directory) or _is_symlink(path):
            raise StoreError("Refusing to follow a symlinked JustNow store")
        if not path.is_file():
            raise StoreError("JustNow history database is not available")
        return _connect_readonly(path)


def _connect_readonly(path: Path) -> sqlite3.Connection:
    """Open a history database without checkpointing or copying it.

    A checkpointed store is opened immutable so SQLite does not create WAL or
    SHM sidecars. A store with a real WAL is opened read-only so recent
    commits stay visible, with checkpoint-on-close disabled so this process
    does not rewrite the database or the WAL.
    """
    if _is_symlink(path):
        raise StoreError("Refusing to follow a symlinked JustNow store")
    wal = Path(str(path) + "-wal")
    shm = Path(str(path) + "-shm")
    if _is_symlink(wal) or _is_symlink(shm):
        raise StoreError("Refusing to follow a symlinked JustNow store")
    try:
        has_wal = wal.is_file() and wal.stat().st_size > 0
    except OSError:
        raise StoreError("Could not read JustNow history") from None
    mode = "mode=ro" if has_wal else "mode=ro&immutable=1"
    uri = "file:" + quote(path.as_posix(), safe="/:") + "?" + mode
    try:
        connection = sqlite3.connect(uri, uri=True, timeout=2.0)
    except sqlite3.Error:
        raise StoreError("Could not read JustNow history") from None
    connection.row_factory = sqlite3.Row
    try:
        if hasattr(sqlite3, "SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE"):
            connection.setconfig(sqlite3.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, True)
        if hasattr(sqlite3, "SQLITE_DBCONFIG_DEFENSIVE"):
            connection.setconfig(sqlite3.SQLITE_DBCONFIG_DEFENSIVE, True)
        connection.execute("PRAGMA query_only=ON")
        connection.execute("PRAGMA busy_timeout=2000")
    except sqlite3.Error:
        connection.close()
        raise StoreError("Could not read JustNow history") from None
    return connection


def _search_text(
    connection: sqlite3.Connection,
    query: str,
    limit: int,
    since: float | None,
) -> list[sqlite3.Row]:
    tokens = tokenize(query)
    try:
        if not tokens:
            return _scan(connection, limit, since, lambda text: query.casefold() in text.casefold())
        other = [token for token in tokens if not token.isascii()]
        ascii_tokens = [token for token in tokens if token.isascii()]
        if other and not ascii_tokens:
            return _scan(
                connection,
                limit,
                since,
                lambda text: all(token.casefold() in text.casefold() for token in other),
            )
        if other:
            # FTS can match a common ASCII token across the whole history.
            # Walk that cursor until enough rows also contain the non-ASCII
            # terms, then stop so the rest of the OCR text stays unread.
            folded = [token.casefold() for token in other]
            matched: list[sqlite3.Row] = []
            for row in _iter_fts(connection, ascii_tokens, since):
                text = row["text"]
                if isinstance(text, str) and all(token in text.casefold() for token in folded):
                    matched.append(row)
                    if len(matched) >= limit:
                        break
            return matched
        return list(_iter_fts(connection, ascii_tokens, since, limit=limit))
    except sqlite3.Error:
        raise StoreError("Could not search recognized text") from None


def _iter_fts(
    connection: sqlite3.Connection,
    tokens: list[str],
    since: float | None,
    limit: int | None = None,
):
    sql = """
        SELECT frame_text.frame_id AS frame_id,
               frame_text.timestamp AS timestamp,
               frame_text.text AS text
        FROM frame_text_fts
        JOIN frame_text ON frame_text.frame_id = frame_text_fts.frame_id
        WHERE frame_text_fts MATCH ?
    """
    parameters: list[Any] = [fts_query(tokens)]
    if since is not None:
        sql += " AND frame_text.timestamp >= ?"
        parameters.append(since)
    sql += " ORDER BY frame_text.timestamp DESC"
    if limit is not None:
        sql += " LIMIT ?"
        parameters.append(limit)
    cursor = connection.execute(sql, parameters)
    try:
        yield from cursor
    finally:
        cursor.close()


def _scan(connection, limit, since, predicate) -> list[sqlite3.Row]:
    sql = "SELECT frame_id, timestamp, text FROM frame_text"
    parameters: list[Any] = []
    if since is not None:
        sql += " WHERE timestamp >= ?"
        parameters.append(since)
    sql += " ORDER BY timestamp DESC"
    matched = []
    for row in connection.execute(sql, parameters):
        if predicate(row["text"]):
            matched.append(row)
            if limit is not None and len(matched) >= limit:
                break
    return matched


def _frame_metadata(connection: sqlite3.Connection, frame_ids: list[str]) -> dict[str, dict[str, Any]]:
    if not frame_ids:
        return {}
    placeholders = ",".join("?" for _ in frame_ids)
    try:
        rows = connection.execute(
            f"""
            SELECT id, captured_at, display_id, display_name
            FROM frames
            WHERE id IN ({placeholders})
            """,
            frame_ids,
        ).fetchall()
    except sqlite3.Error:
        raise StoreError("Could not read JustNow capture metadata") from None
    return {
        row["id"]: {
            "capturedAt": _iso(row["captured_at"]),
            "displayId": row["display_id"],
            "displayName": row["display_name"],
        }
        for row in rows
    }


def _read_status(path: Path) -> dict[str, Any]:
    """Return allowlisted status fields. Malformed values become absent, not a crash."""
    try:
        return _read_status_fields(path)
    except (OSError, UnicodeError, ValueError, TypeError):
        return {}


def _allowlisted(value: Any, allowed: set[str]) -> str | None:
    if isinstance(value, str) and value in allowed:
        return value
    return None


def _read_status_fields(path: Path) -> dict[str, Any]:
    if _is_symlink(path.parent) or _is_symlink(path) or not path.is_file():
        return {}
    raw = _read_limited(path, MAX_STATUS_BYTES)
    import json

    payload = json.loads(raw)
    if not isinstance(payload, dict) or payload.get("version") != STATUS_VERSION:
        return {}
    published: dict[str, Any] = {}
    capture_status = _allowlisted(payload.get("captureStatus"), CAPTURE_STATUS_TOKENS)
    if capture_status is not None:
        published["captureStatus"] = capture_status
    recording = _allowlisted(payload.get("recording"), RECORDING_VALUES)
    if recording is not None:
        published["recording"] = recording
    permission = _allowlisted(payload.get("screenRecordingPermission"), PERMISSION_VALUES)
    if permission is not None:
        published["screenRecordingPermission"] = permission
    updated = _parse_time(payload.get("updatedAt"))
    if updated is not None:
        published["updatedAt"] = _iso(updated)
    for key in ("appVersion", "appBuild"):
        value = payload.get(key)
        if isinstance(value, str) and VERSION_TEXT.fullmatch(value):
            published[key] = value
    return published


def _read_limited(path: Path, max_bytes: int) -> str:
    flags = os.O_RDONLY | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
    descriptor = os.open(path, flags)
    try:
        chunks = []
        remaining = max_bytes + 1
        while remaining > 0:
            chunk = os.read(descriptor, remaining)
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        data = b"".join(chunks)
    finally:
        os.close(descriptor)
    if len(data) > max_bytes:
        raise ValueError("status snapshot is too large")
    return data.decode("utf-8")


def _snippet(text: str, query: str) -> tuple[str, bool]:
    folded = text.casefold()
    needles = [token.casefold() for token in tokenize(query)] or [query.strip().casefold()]
    index = -1
    for needle in needles:
        index = folded.find(needle)
        if index >= 0:
            break
    if index < 0:
        excerpt = " ".join(text[:SNIPPET_CHARACTERS].split())
        return excerpt, len(text) > SNIPPET_CHARACTERS
    start = max(0, index - SNIPPET_CHARACTERS // 4)
    end = min(len(text), start + SNIPPET_CHARACTERS)
    excerpt = " ".join(text[start:end].split())
    if start > 0:
        excerpt = "…" + excerpt
    if end < len(text):
        excerpt = excerpt + "…"
    return excerpt, start > 0 or end < len(text)


def _bounded_limit(limit: int, maximum: int) -> int:
    if not isinstance(limit, int) or isinstance(limit, bool) or limit < 1:
        raise StoreError("limit must be a positive integer")
    return min(limit, maximum)


def _require_uuid(value: str) -> str:
    if not isinstance(value, str):
        raise StoreError("capture_id must be a UUID")
    parts = value.split("-")
    if [len(part) for part in parts] != [8, 4, 4, 4, 12]:
        raise StoreError("capture_id must be a UUID")
    try:
        if any(character not in "0123456789abcdefABCDEF" for part in parts for character in part):
            raise ValueError
    except ValueError:
        raise StoreError("capture_id must be a UUID") from None
    return value.upper()


def _parse_time(value: Any) -> float | None:
    if not isinstance(value, str) or not value or len(value) > 40:
        return None
    text = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return None
    return parsed.timestamp()


def _iso(timestamp: float) -> str:
    return (
        datetime.fromtimestamp(timestamp, timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )


def _is_symlink(path: Path) -> bool:
    try:
        return path.is_symlink()
    except OSError:
        return False
