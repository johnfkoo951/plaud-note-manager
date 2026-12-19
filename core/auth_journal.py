"""Append-only journal of auth lifecycle events (no secrets).

Plaud 4.0's renewal rules were learned from timestamps after the fact: which
refresh failed, when the app last renewed its login, whether a silent
recovery ran. This file keeps those moments so the next failure can be read
instead of reconstructed. Each line is one JSON object; credentials appear
only as short SHA-256 fingerprints.

Writing is best-effort: a journal problem must never break an auth path.
"""

from __future__ import annotations

import hashlib
import json
import os
import time
from typing import Any

MAX_BYTES = 512 * 1024
"""Past this size the oldest half of the journal is dropped."""


def journal_path():
    # Resolved at call time: tests redirect REJECTION_FILE to a temp dir, and
    # the journal follows it there.
    from . import auth_status

    return auth_status.REJECTION_FILE.with_name("auth_journal.jsonl")


def fingerprint(token: str | None) -> str | None:
    """Eight hex chars identifying a token without revealing it."""
    if not token:
        return None
    value = token.strip()
    if value.lower().startswith("bearer "):
        value = value[7:].strip()
    return hashlib.sha256(value.encode()).hexdigest()[:8] if value else None


def record(event: str, *, now: int | None = None, **fields: Any) -> None:
    """Append one event. Never raises."""
    now = int(time.time()) if now is None else now
    entry: dict[str, Any] = {
        "ts": now,
        "at": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now)),
        "event": event,
    }
    entry.update({key: value for key, value in fields.items() if value is not None})
    entry.setdefault("pid", os.getpid())
    try:
        path = journal_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        line = json.dumps(entry, ensure_ascii=False, default=str) + "\n"
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(line)
        if path.stat().st_size > MAX_BYTES:
            _truncate_oldest_half(path)
    except OSError:
        pass


def _truncate_oldest_half(path) -> None:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines(keepends=True)
    keep = lines[len(lines) // 2 :]
    temp = path.with_suffix(".tmp")
    temp.write_text("".join(keep), encoding="utf-8")
    os.replace(temp, path)


def tail(limit: int = 30) -> list[dict[str, Any]]:
    """The newest `limit` events, oldest first. Unreadable lines are skipped."""
    try:
        lines = journal_path().read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []
    events: list[dict[str, Any]] = []
    for line in lines[-max(limit, 0) :] if limit else []:
        try:
            item = json.loads(line)
        except ValueError:
            continue
        if isinstance(item, dict):
            events.append(item)
    return events
