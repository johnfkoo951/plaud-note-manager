"""Plaud 4.0 identifiers and the per-account API generation marker.

Plaud migrated accounts to "Plaud Intelligence" (API 4.0) in December 2026.
The old endpoints (`/file/simple/web`, `/filetag/`, `/file/detail/…`) answer a
migrated account with HTTP 200 + business status ``-1800907`` ("Account
migrated to 4.0"), and the rebuilt file system lives under `/file-app/v4/…`.

Migration kept every old identifier, only prefixed (verified live 2026-12-11
against a migrated account: every recording and folder matched):

    old file id  X (32 hex)   ->  file  of_X
                                  node  on_f_X   (the recording itself)
                                  node  on_w_X   (its wrapper "file folder")
    old folder id Y (32 hex)  ->  node  on_fd_Y

A user folder holds wrappers; each wrapper holds the recording node plus any
artifacts (notes, markdown).  Recordings made after the migration get fresh
ids (``f_…`` / ``n_…``) that have no legacy form.

The local database keeps legacy ids for migrated recordings and folders, so
vault notes, ``plaudnote://`` links and ``data/transcripts/<id>`` keep working;
only new recordings carry v4 ids locally.  Translation happens at the API
boundary through the helpers below.
"""

from __future__ import annotations

import json
import os
import re
import time
from pathlib import Path

LEGACY_ID = re.compile(r"[0-9a-f]{32}")

# Business status a pre-4.0 endpoint returns for a migrated account.
ACCOUNT_MIGRATED_STATUS = -1800907
# v4 node errors (from the web bundle's error table).
NODE_NOT_FOUND_STATUS = -1800311
VERSION_CONFLICT_STATUS = -1800313
# "User data migration in progress" — transient, never an auth verdict.
DATA_MIGRATING_STATUS = -423

ROOT_NODE_ID = "root"
SYSTEM_FOLDER_NORMAL = 0
SYSTEM_FOLDER_RECORDINGS = 1  # web "Recordings" == the app's Unfiled
SYSTEM_FOLDER_TRASH = 4

API_V3 = "v3"
API_V4 = "v4"

PLAUD_WEB_FILE_URL = "https://web.plaud.ai/file/"


def is_legacy_id(value: str) -> bool:
    return bool(LEGACY_ID.fullmatch(value or ""))


def v4_file_id(local_id: str) -> str:
    """Local recording id -> the id `/file-app/v4/files/…` expects."""
    return f"of_{local_id}" if is_legacy_id(local_id) else local_id


def local_file_id(file_id: str) -> str:
    """v4 file id -> the id the local database uses."""
    if file_id.startswith("of_") and is_legacy_id(file_id[3:]):
        return file_id[3:]
    return file_id


def legacy_node_ids(local_id: str) -> tuple[str, str] | None:
    """(recording node, wrapper node) for a migrated recording, else None."""
    if not is_legacy_id(local_id):
        return None
    return f"on_f_{local_id}", f"on_w_{local_id}"


def local_id_from_node(node_id: str) -> str | None:
    """Recording id for a migrated recording or wrapper node, else None."""
    for prefix in ("on_f_", "on_w_"):
        if node_id.startswith(prefix) and is_legacy_id(node_id[len(prefix) :]):
            return node_id[len(prefix) :]
    return None


def v4_folder_id(local_id: str) -> str:
    return f"on_fd_{local_id}" if is_legacy_id(local_id) else local_id


def local_folder_id(node_id: str) -> str:
    if node_id.startswith("on_fd_") and is_legacy_id(node_id[6:]):
        return node_id[6:]
    return node_id


# ---------- which API generation this account speaks ----------


def _marker_path() -> Path:
    override = os.environ.get("PLAUD_API_MARKER_FILE")
    if override:
        return Path(override)
    from .paths import DATA_DIR

    return DATA_DIR / "plaud_api.json"


def read_api_version(workspace_id: str | None = None) -> str | None:
    """The recorded API generation, or None when unknown.

    With a workspace id, a marker recorded for a different workspace is
    ignored — another account may not have been migrated yet.
    """
    forced = os.environ.get("PLAUD_API_VERSION", "").strip().lower()
    if forced in (API_V3, API_V4):
        return forced
    try:
        data = json.loads(_marker_path().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    version = data.get("version")
    if version not in (API_V3, API_V4):
        return None
    recorded_wid = data.get("workspace_id")
    if workspace_id and recorded_wid and recorded_wid != workspace_id:
        return None
    return version


def record_api_version(version: str, workspace_id: str | None = None) -> None:
    """Persist the account's API generation (atomic write, best effort)."""
    path = _marker_path()
    payload = {"version": version, "workspace_id": workspace_id, "detected_at": int(time.time())}
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload) + "\n", encoding="utf-8")
        os.replace(tmp, path)
    except OSError:
        pass


def web_file_url(local_id: str) -> str:
    """The web.plaud.ai link for a recording.

    Plaud Web 4.0 routes `/file/<v4 id>`; a pre-4.0 account still uses the
    bare legacy id.
    """
    if read_api_version() == API_V4:
        return PLAUD_WEB_FILE_URL + v4_file_id(local_id)
    return PLAUD_WEB_FILE_URL + local_id
