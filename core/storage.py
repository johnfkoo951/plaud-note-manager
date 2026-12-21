"""SQLite-backed metadata + content cache for Plaud files."""

from __future__ import annotations

import json
import re
import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator, Literal

from .config import PROJECT_ROOT
from .models import FileContent, FileStatus, Folder, PlaudFile
from .recording_search import Query
from .tags import normalize_tags

DEFAULT_DB = PROJECT_ROOT / "data" / "plaud.db"

# Bump when SCHEMA_TABLES/_migrate change; gates the migration fast-path.
SCHEMA_VERSION = 5
# Plaud 4.0's recording list trails a move by up to about a minute. A folder
# change made locally (app, CLI, undo) outranks the listing for this long.
LISTING_FOLDER_HOLD_SECONDS = 600
CONTENT_EMPTY_RETRY_SECONDS = 60 * 60
CONTENT_FAILURE_RETRY_SECONDS = 5 * 60

SCHEMA_TABLES = """
CREATE TABLE IF NOT EXISTS files (
    id          TEXT PRIMARY KEY,
    filename    TEXT,
    filesize    INTEGER,
    duration    REAL,
    edit_time   INTEGER,
    start_time  INTEGER,
    is_trash    INTEGER NOT NULL DEFAULT 0,
    status      TEXT NOT NULL DEFAULT 'new',
    local_path  TEXT,
    -- Local-only reading state; upsert_file never touches these, so they
    -- survive cloud syncs. seen_at NULL = the user has not opened it yet.
    seen_at     INTEGER,
    starred     INTEGER NOT NULL DEFAULT 0,
    synced_at   INTEGER NOT NULL,
    updated_at  INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS folders (
    id      TEXT PRIMARY KEY,
    name    TEXT NOT NULL,
    icon    TEXT,
    color   TEXT,
    synced_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS file_folders (
    file_id   TEXT NOT NULL,
    folder_id TEXT NOT NULL,
    PRIMARY KEY (file_id, folder_id)
);
CREATE TABLE IF NOT EXISTS file_content (
    file_id      TEXT PRIMARY KEY,
    title        TEXT,
    transcript   TEXT,
    outline      TEXT,
    summary_md   TEXT,
    summary_extra TEXT,
    keywords     TEXT,
    fetched_at   INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS content_fetch_attempts (
    file_id          TEXT PRIMARY KEY,
    source_edit_time INTEGER,
    outcome          TEXT NOT NULL CHECK (outcome IN ('empty', 'failed')),
    attempted_at     INTEGER NOT NULL,
    retry_after      INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS cmds_transcripts (
    file_id     TEXT NOT NULL,
    model       TEXT NOT NULL,
    language    TEXT,
    text        TEXT,
    segments    TEXT,
    fetched_at  INTEGER NOT NULL,
    PRIMARY KEY (file_id, model)
);
CREATE TABLE IF NOT EXISTS speakers (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    name      TEXT NOT NULL UNIQUE,
    is_self   INTEGER NOT NULL DEFAULT 0,
    notes     TEXT,
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS note_metadata (
    file_id         TEXT PRIMARY KEY,
    title           TEXT,
    description     TEXT,
    note_type       TEXT,
    status          TEXT NOT NULL DEFAULT 'unread',
    usage_status    TEXT NOT NULL DEFAULT 'unused',
    category        TEXT,
    folder_id       TEXT,
    folder_name     TEXT,
    vault_path      TEXT,
    draft_path      TEXT,
    final_note_path TEXT,
    metadata_json   TEXT,
    generated_at    INTEGER,
    updated_at      INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS note_tags (
    file_id    TEXT NOT NULL,
    tag        TEXT NOT NULL,
    source     TEXT NOT NULL DEFAULT 'manual',
    created_at INTEGER NOT NULL,
    PRIMARY KEY (file_id, tag)
);
CREATE TABLE IF NOT EXISTS note_reuse (
    file_id    TEXT NOT NULL,
    channel    TEXT NOT NULL,
    status     TEXT NOT NULL DEFAULT 'flagged',
    note       TEXT,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (file_id, channel)
);
CREATE TABLE IF NOT EXISTS dual_pipeline (
    file_id          TEXT PRIMARY KEY,
    status           TEXT NOT NULL DEFAULT 'marked',
    speaker_proposal TEXT,
    speaker_map      TEXT,
    vault_path       TEXT,
    error            TEXT,
    updated_at       INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS note_references (
    file_id    TEXT NOT NULL,
    path       TEXT NOT NULL,
    kind       TEXT NOT NULL,
    title      TEXT,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (file_id, path)
);
"""

SCHEMA_INDEXES = """
CREATE INDEX IF NOT EXISTS files_status_idx ON files(status);
CREATE INDEX IF NOT EXISTS files_edit_time_idx ON files(edit_time DESC);
CREATE INDEX IF NOT EXISTS files_trash_idx ON files(is_trash);
CREATE INDEX IF NOT EXISTS note_tags_tag_idx ON note_tags(tag);
CREATE INDEX IF NOT EXISTS note_refs_file_idx ON note_references(file_id);
CREATE INDEX IF NOT EXISTS file_folders_folder_idx ON file_folders(folder_id);
CREATE INDEX IF NOT EXISTS note_reuse_channel_idx ON note_reuse(channel, status);
"""


class Storage:
    def __init__(self, db_path: Path = DEFAULT_DB) -> None:
        db_path.parent.mkdir(parents=True, exist_ok=True)
        self._db_path = db_path
        self._fts_ok = False
        with self._connect() as conn:
            # The CLI creates Storage for even small local reads. Do not run
            # schema/index DDL and take a writer lock on every invocation.
            if conn.execute("PRAGMA user_version").fetchone()[0] < SCHEMA_VERSION:
                conn.executescript(SCHEMA_TABLES)
                self._migrate(conn)
                conn.executescript(SCHEMA_INDEXES)
            self._fts_ok = self._ensure_search_index(conn)

    # ---------- full-content search (FTS5 trigram — Korean substring OK) ----------

    def _ensure_search_index(self, conn: sqlite3.Connection) -> bool:
        """Create the recording FTS table and backfill it once. Returns False
        (search disabled) if this SQLite build lacks FTS5/trigram."""
        try:
            if not conn.execute(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'recording_fts'"
            ).fetchone():
                conn.execute(
                    "CREATE VIRTUAL TABLE recording_fts "
                    "USING fts5(file_id UNINDEXED, title, body, tokenize='trigram')"
                )
        except sqlite3.OperationalError:
            return False
        # FTS COUNT scans the entire virtual table. Only emptiness matters;
        # LIMIT 1 makes opening a large library independent of its row count.
        has_fts = conn.execute("SELECT 1 FROM recording_fts LIMIT 1").fetchone()
        if not has_fts and conn.execute("SELECT 1 FROM file_content LIMIT 1").fetchone():
            self._backfill_search_index(conn)
        return True

    @staticmethod
    def _transcript_text(transcript_json: str | None) -> str:
        if not transcript_json:
            return ""
        try:
            segs = json.loads(transcript_json)
        except (TypeError, json.JSONDecodeError):
            return ""
        return " ".join(str(s.get("content", "")) for s in segs if isinstance(s, dict))

    def _index_one(
        self, conn: sqlite3.Connection, file_id: str, title, transcript, summary
    ) -> None:
        body = "\n".join(
            part for part in (self._transcript_text(transcript), summary or "") if part
        )
        conn.execute("DELETE FROM recording_fts WHERE file_id = ?", (file_id,))
        conn.execute(
            "INSERT INTO recording_fts (file_id, title, body) VALUES (?, ?, ?)",
            (file_id, title or "", body),
        )

    def _backfill_search_index(self, conn: sqlite3.Connection) -> None:
        rows = conn.execute(
            "SELECT file_id, title, transcript, summary_md FROM file_content"
        ).fetchall()
        for r in rows:
            self._index_one(conn, r["file_id"], r["title"], r["transcript"], r["summary_md"])

    def rebuild_search_index(self) -> int:
        """Drop and rebuild the FTS index from scratch. Returns rows indexed."""
        with self._connect() as conn:
            if not self._ensure_search_index(conn):
                return 0
            conn.execute("DELETE FROM recording_fts")
            self._backfill_search_index(conn)
            return conn.execute("SELECT COUNT(*) FROM recording_fts").fetchone()[0]

    def search_recordings(self, query: str, *, limit: int = 200) -> list[dict]:
        """Search cached recordings. Terms are ANDed, quotes group phrases, '-' excludes."""
        return self.search_parsed(Query.parse(query), limit=limit)

    def search_parsed(
        self, query: Query, *, limit: int, ids: list[str] | None = None
    ) -> list[dict]:
        if not query.terms or limit <= 0 or ids == []:
            return []
        with self._connect() as conn:
            indexed = [t for t in query.terms if len(t) >= 3] if self._fts_ok else []
            hits = None
            if indexed:
                try:
                    hits = self._search_hits(conn, query, indexed, limit, ids)
                except sqlite3.OperationalError:
                    pass
            if hits is None:
                hits = self._search_like(conn, query, limit, ids)
            # Literal matches always precede glossary-only matches. Each
            # alternative is bound as text, never interpolated into FTS syntax.
            if query.expanded and len(hits) < limit:
                seen = {hit["file_id"] for hit in hits}
                extra = self._search_hits(conn, query, [], limit, ids, expand=True)
                hits.extend(hit for hit in extra if hit["file_id"] not in seen)
            return hits[:limit]

    def _search_like(self, conn, query, limit, ids):
        return self._search_hits(conn, query, [], limit, ids)

    def _search_hits(
        self,
        conn: sqlite3.Connection,
        query: Query,
        indexed: list[str],
        limit: int,
        ids: list[str] | None,
        *,
        expand: bool = False,
    ) -> list[dict]:
        terms, excluded = query.terms, query.excluded
        # Same field tiers as Database.searchContent. Rank *before* LIMIT, even
        # for two-syllable words where a trigram index has no useful tokens.
        phrase = " ".join(terms)
        contains = "instr(lower(COALESCE(title, '')), lower(?)) > 0"
        in_title = [contains] * len(terms)
        tier = f"""CASE WHEN title = ? COLLATE NOCASE THEN 0
                        WHEN {contains} THEN 1
                        WHEN {" AND ".join(in_title)} THEN 2
                        WHEN {" OR ".join(in_title)} THEN 3 ELSE 4 END"""
        params = [phrase, phrase, *terms, *terms]
        filters = []
        if ids is not None:
            filters.append("file_id IN (SELECT value FROM json_each(?))")
            params.append(json.dumps(ids))
        if indexed:
            filters.append("recording_fts MATCH ?")
            params.append(" AND ".join('"' + t.replace('"', '""') + '"' for t in indexed))
        remaining = query.groups if expand else [[t] for t in terms if t not in indexed]
        clause = "(COALESCE(title, '') LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\')"
        for group in remaining:
            filters.append("(" + " OR ".join([clause] * len(group)) + ")")
        filters.extend(["NOT " + clause] * len(excluded))
        for t in [word for group in remaining for word in group] + excluded:
            escaped = t.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
            params.extend([f"%{escaped}%"] * 2)
        params.append(limit)
        source = "recording_fts"
        if not self._fts_ok:
            conn.create_function("plaud_transcript_text", 1, self._transcript_text)
            source = (
                "(SELECT rowid, file_id, title, COALESCE(summary_md, '') || char(10) || "
                "plaud_transcript_text(transcript) AS body FROM file_content)"
            )
        rank = "bm25(recording_fts, 0.0, 10.0, 1.0)" if indexed else "0.0"
        use_snippet = not remaining
        projection = (
            "file_id, snippet(recording_fts, -1, '«', '»', '…', 12) AS snippet,"
            if use_snippet
            else ""
        )
        sql = f"""SELECT {projection} rowid AS rid, {tier} AS tier, {rank} AS score
                    FROM {source} WHERE {" AND ".join(filters)}
                   ORDER BY tier, score, rid LIMIT ?"""
        # Keep full transcripts out of the sort and resolve the entire page of
        # filenames in this read, not one new SQLite connection per result.
        fields = "page.file_id, page.snippet" if use_snippet else "src.file_id, src.title, src.body"
        join = "" if use_snippet else f"JOIN {source} AS src ON src.rowid = page.rid"
        sql = f"""WITH page AS MATERIALIZED ({sql})
                  SELECT {fields}, tier, f.filename FROM page {join}
                  LEFT JOIN files AS f ON f.id = file_id ORDER BY tier, score, rid"""
        hits = []
        preview_terms = query.expanded + terms if expand else terms
        for row in conn.execute(sql, params):
            snippet = (
                row["snippet"]
                if use_snippet
                else self._like_snippet(row["body"], row["title"], preview_terms)
            )
            hits.append(
                {
                    "file_id": row["file_id"],
                    "filename": row["filename"],
                    "snippet": snippet or "",
                    "match": "glossary"
                    if expand
                    else ("exact_title", "title_phrase", "title", "mixed", "body")[row["tier"]],
                }
            )
        return hits

    @staticmethod
    def _like_snippet(body: str | None, title: str | None, terms: list[str]) -> str:
        # Prefer the actual utterance to a title. SQLite LIKE folds ASCII only.
        for text in (body or "", title or ""):
            for term in terms:
                match = re.search(re.escape(term), text, re.IGNORECASE | re.ASCII)
                if match:
                    start, end = match.span()
                    left, right = max(0, start - 12), end + 60
                    return (
                        ("…" if left else "")
                        + f"{text[left:start]}«{match[0]}»{text[end:right]}"
                        + ("…" if right < len(text) else "")
                    )
        return ""

    def _migrate(self, conn: sqlite3.Connection) -> None:
        # Version-gate the (idempotent) migrations so an up-to-date DB skips the
        # PRAGMA table_info diffing on every open.
        version = conn.execute("PRAGMA user_version").fetchone()[0]
        if version >= SCHEMA_VERSION:
            return
        cols = {row[1] for row in conn.execute("PRAGMA table_info(files)")}
        if "is_trash" not in cols:
            conn.execute("ALTER TABLE files ADD COLUMN is_trash INTEGER NOT NULL DEFAULT 0")
        if "start_time" not in cols:
            conn.execute("ALTER TABLE files ADD COLUMN start_time INTEGER")
        if "seen_at" not in cols:
            conn.execute("ALTER TABLE files ADD COLUMN seen_at INTEGER")
            # The pre-existing library counts as "seen" — only recordings that
            # arrive after this migration should light up as unread.
            conn.execute("UPDATE files SET seen_at = strftime('%s','now')")
        if "starred" not in cols:
            conn.execute("ALTER TABLE files ADD COLUMN starred INTEGER NOT NULL DEFAULT 0")
        note_cols = {row[1] for row in conn.execute("PRAGMA table_info(note_metadata)")}
        if note_cols:
            if "usage_status" not in note_cols:
                conn.execute(
                    "ALTER TABLE note_metadata ADD COLUMN usage_status TEXT "
                    "NOT NULL DEFAULT 'unused'"
                )
            if "category" not in note_cols:
                conn.execute("ALTER TABLE note_metadata ADD COLUMN category TEXT")
            if "folder_id" not in note_cols:
                conn.execute("ALTER TABLE note_metadata ADD COLUMN folder_id TEXT")
            if "folder_name" not in note_cols:
                conn.execute("ALTER TABLE note_metadata ADD COLUMN folder_name TEXT")
        if "folder_set_at" not in cols:
            conn.execute("ALTER TABLE files ADD COLUMN folder_set_at INTEGER")
        # Stamp every local folder change, whoever writes it (the Swift app
        # writes file_folders directly). A metadata sync clears its own stamps.
        for event, row in (("INSERT", "NEW"), ("DELETE", "OLD")):
            conn.execute(
                f"CREATE TRIGGER IF NOT EXISTS file_folders_stamp_{event.lower()} "
                f"AFTER {event} ON file_folders BEGIN "
                "UPDATE files SET folder_set_at = CAST(strftime('%s','now') AS INTEGER) "
                f"WHERE id = {row}.file_id; END"
            )
        conn.execute(f"PRAGMA user_version = {SCHEMA_VERSION}")

    @contextmanager
    def _connect(self) -> Iterator[sqlite3.Connection]:
        conn = sqlite3.connect(self._db_path)
        conn.row_factory = sqlite3.Row
        # WAL mode lets Swift readers/writers and Python writers share the
        # database concurrently without locking each other out.
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        # Wait (instead of failing immediately) when another writer holds the lock.
        conn.execute("PRAGMA busy_timeout=5000")
        try:
            yield conn
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            conn.close()

    # ---------- files ----------

    def upsert_file(self, file: PlaudFile, *, now: int, is_trash: int = 0) -> None:
        self.upsert_files([file], now=now, is_trash=is_trash)

    def upsert_files(self, files: list[PlaudFile], *, now: int, is_trash: int = 0) -> None:
        """Save a sync page in one transaction, preserving local read/star state."""
        if not files:
            return
        with self._connect() as conn:
            conn.executemany(
                """
                INSERT INTO files (id, filename, filesize, duration, edit_time,
                                   start_time, is_trash, status, synced_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 'new', ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    filename   = excluded.filename,
                    -- Plaud 4.0 listings carry no size: keep the known one.
                    filesize   = COALESCE(excluded.filesize, files.filesize),
                    duration   = excluded.duration,
                    edit_time  = excluded.edit_time,
                    start_time = excluded.start_time,
                    is_trash   = excluded.is_trash,
                    synced_at  = excluded.synced_at,
                    updated_at = excluded.updated_at
                """,
                [
                    (
                        file.id,
                        file.filename or file.fullname,
                        file.filesize,
                        file.duration,
                        file.edit_time,
                        file.start_time,
                        is_trash,
                        now,
                        now,
                    )
                    for file in files
                ],
            )
            self._apply_listing_folders(conn, files)

    def _apply_listing_folders(self, conn: sqlite3.Connection, files: list[PlaudFile]) -> None:
        """Plaud 4.0 lists every recording with its folder, so a metadata sync
        keeps folder membership current without a content fetch.

        folder_id None = the listing did not say (pre-4.0): leave as is. The
        listing lags a move, so a folder changed locally within
        LISTING_FOLDER_HOLD_SECONDS is not overwritten by it.
        """
        placed = {f.id: f.folder_id or "" for f in files if f.folder_id is not None}
        if not placed:
            return
        ids = list(placed)
        current: dict[str, str] = {}
        stamps: dict[str, int | None] = {}
        for start in range(0, len(ids), 500):
            chunk = ids[start : start + 500]
            marks = ",".join("?" * len(chunk))
            for row in conn.execute(
                f"SELECT file_id, folder_id FROM file_folders WHERE file_id IN ({marks})", chunk
            ):
                current[row[0]] = row[1]
            for row in conn.execute(
                f"SELECT id, folder_set_at FROM files WHERE id IN ({marks})", chunk
            ):
                stamps[row[0]] = row[1]
        hold_until = int(time.time()) - LISTING_FOLDER_HOLD_SECONDS
        changed = [
            fid
            for fid, folder in placed.items()
            if current.get(fid, "") != folder and (stamps.get(fid) or 0) <= hold_until
        ]
        if not changed:
            return
        conn.executemany("DELETE FROM file_folders WHERE file_id = ?", [(fid,) for fid in changed])
        conn.executemany(
            "INSERT INTO file_folders (file_id, folder_id) VALUES (?, ?)",
            [(fid, placed[fid]) for fid in changed if placed[fid]],
        )
        # These came from the server, not a local edit: drop the stamps.
        conn.executemany(
            "UPDATE files SET folder_set_at = NULL WHERE id = ?", [(fid,) for fid in changed]
        )

    def mark_downloaded(self, file_id: str, local_path: Path, *, now: int) -> None:
        with self._connect() as conn:
            conn.execute(
                """UPDATE files SET status = ?, local_path = ?, updated_at = ?
                    WHERE id = ?""",
                (FileStatus.DOWNLOADED.value, str(local_path), now, file_id),
            )

    def files_by_status(self, status: FileStatus) -> list[sqlite3.Row]:
        with self._connect() as conn:
            return list(
                conn.execute(
                    "SELECT * FROM files WHERE status = ? ORDER BY edit_time DESC",
                    (status.value,),
                )
            )

    def get_file_row(self, file_id: str) -> sqlite3.Row | None:
        with self._connect() as conn:
            return conn.execute("SELECT * FROM files WHERE id = ?", (file_id,)).fetchone()

    def mark_seen(self, file_id: str, *, now: int) -> None:
        with self._connect() as conn:
            conn.execute(
                "UPDATE files SET seen_at = ? WHERE id = ? AND seen_at IS NULL",
                (now, file_id),
            )

    def set_starred(self, file_id: str, starred: bool) -> None:
        with self._connect() as conn:
            conn.execute(
                "UPDATE files SET starred = ? WHERE id = ?",
                (1 if starred else 0, file_id),
            )

    def set_trash(self, file_id: str, trashed: bool, *, now: int) -> None:
        """Mirror a trash/restore made on Plaud before the next sync sees it."""
        with self._connect() as conn:
            conn.execute(
                "UPDATE files SET is_trash = ?, updated_at = ? WHERE id = ?",
                (1 if trashed else 0, now, file_id),
            )

    def forget_file(self, file_id: str) -> None:
        """A recording deleted for good on Plaud: drop its row (content and
        local notes stay, keyed by id, in case they are wanted)."""
        with self._connect() as conn:
            conn.execute("DELETE FROM file_folders WHERE file_id = ?", (file_id,))
            conn.execute("DELETE FROM files WHERE id = ?", (file_id,))

    # Cheap id-set accessors for derived progress (core/progress.py).

    def active_file_ids(self) -> set[str]:
        with self._connect() as conn:
            return {r[0] for r in conn.execute("SELECT id FROM files WHERE is_trash = 0")}

    def cached_file_ids(self) -> set[str]:
        with self._connect() as conn:
            return {r[0] for r in conn.execute("SELECT file_id FROM file_content")}

    def cmds_transcribed_file_ids(self) -> set[str]:
        with self._connect() as conn:
            return {r[0] for r in conn.execute("SELECT DISTINCT file_id FROM cmds_transcripts")}

    def counts(self) -> dict[str, Any]:
        """Library summary counts for the status dashboard."""
        with self._connect() as conn:

            def one(sql: str) -> int:
                return int(conn.execute(sql).fetchone()[0])

            usage = {
                row[0]: int(row[1])
                for row in conn.execute(
                    "SELECT usage_status, COUNT(*) FROM note_metadata GROUP BY usage_status"
                )
            }
            return {
                "total": one("SELECT COUNT(*) FROM files WHERE is_trash = 0"),
                "trash": one("SELECT COUNT(*) FROM files WHERE is_trash = 1"),
                "unfiled": one(
                    "SELECT COUNT(*) FROM files WHERE is_trash = 0 "
                    "AND id NOT IN (SELECT file_id FROM file_folders)"
                ),
                "folders": one("SELECT COUNT(*) FROM folders"),
                "cached": one("SELECT COUNT(*) FROM file_content"),
                "usage_status": usage,
            }

    # ---------- folders ----------

    def replace_folders(self, folders: list[Folder], *, now: int) -> None:
        with self._connect() as conn:
            conn.execute("DELETE FROM folders")
            conn.executemany(
                "INSERT INTO folders (id, name, icon, color, synced_at) VALUES (?, ?, ?, ?, ?)",
                [(f.id, f.name, f.icon, f.color, now) for f in folders],
            )
            # Drop file->folder links whose folder no longer exists, so downstream
            # classification/link guards aren't poisoned by orphaned rows.
            conn.execute("DELETE FROM file_folders WHERE folder_id NOT IN (SELECT id FROM folders)")

    def set_file_folders(self, file_id: str, folder_ids: list[str]) -> None:
        with self._connect() as conn:
            conn.execute("DELETE FROM file_folders WHERE file_id = ?", (file_id,))
            conn.executemany(
                "INSERT INTO file_folders (file_id, folder_id) VALUES (?, ?)",
                [(file_id, fid) for fid in folder_ids],
            )

    def files_with_multiple_folders(self) -> list[tuple[str, list[str]]]:
        """Files whose local mapping still holds >1 folder (breaks Plaud web)."""
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT file_id, GROUP_CONCAT(folder_id, char(31)) AS ids
                  FROM file_folders
                 GROUP BY file_id
                HAVING COUNT(*) > 1
                """
            ).fetchall()
        return [(r["file_id"], r["ids"].split(chr(31))) for r in rows]

    def set_file_name(self, file_id: str, name: str, *, now: int) -> None:
        with self._connect() as conn:
            conn.execute(
                "UPDATE files SET filename = ?, updated_at = ? WHERE id = ?",
                (name, now, file_id),
            )

    def list_folders(self) -> list[sqlite3.Row]:
        with self._connect() as conn:
            return list(conn.execute("SELECT * FROM folders ORDER BY name COLLATE NOCASE"))

    def folder_by_name(self, name: str) -> sqlite3.Row | None:
        with self._connect() as conn:
            return conn.execute(
                "SELECT * FROM folders WHERE lower(name) = lower(?) LIMIT 1",
                (name,),
            ).fetchone()

    # ---------- content ----------

    def save_content(self, content: FileContent, *, now: int) -> None:
        # Never persist an empty Plaud result (still-processing recording) — it
        # would create a stale "no content" cache that never self-heals. Folder
        # assignment is independent of content, so still sync that.
        if content.is_empty:
            self.set_file_folders(content.file_id, content.folder_ids)
            return
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO file_content
                    (file_id, title, transcript, outline, summary_md,
                     summary_extra, keywords, fetched_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(file_id) DO UPDATE SET
                    title = excluded.title,
                    transcript = excluded.transcript,
                    outline = excluded.outline,
                    summary_md = excluded.summary_md,
                    summary_extra = excluded.summary_extra,
                    keywords = excluded.keywords,
                    fetched_at = excluded.fetched_at
                """,
                (
                    content.file_id,
                    content.title,
                    json.dumps([s.model_dump() for s in content.transcript], ensure_ascii=False),
                    json.dumps([o.model_dump() for o in content.outline], ensure_ascii=False),
                    content.summary_md,
                    json.dumps(content.summary_extra_md, ensure_ascii=False),
                    json.dumps(content.keywords, ensure_ascii=False),
                    now,
                ),
            )
            if self._fts_ok:
                transcript_json = json.dumps(
                    [s.model_dump() for s in content.transcript], ensure_ascii=False
                )
                self._index_one(
                    conn, content.file_id, content.title, transcript_json, content.summary_md
                )
            conn.execute("DELETE FROM content_fetch_attempts WHERE file_id = ?", (content.file_id,))
        self.set_file_folders(content.file_id, content.folder_ids)

    def record_content_fetch_attempt(
        self,
        file_id: str,
        *,
        source_edit_time: int | None,
        outcome: Literal["empty", "failed"],
        now: int,
    ) -> None:
        """Defer an uncached revision without treating an empty result as content.

        The revision is captured before the request, so a concurrent cloud sync
        exposing newer content makes it immediately eligible again. A successful
        concurrent fetch wins over this failed/empty attempt.
        """
        delay = CONTENT_EMPTY_RETRY_SECONDS if outcome == "empty" else CONTENT_FAILURE_RETRY_SECONDS
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO content_fetch_attempts
                    (file_id, source_edit_time, outcome, attempted_at, retry_after)
                SELECT ?, ?, ?, ?, ?
                 WHERE NOT EXISTS (SELECT 1 FROM file_content WHERE file_id = ?)
                ON CONFLICT(file_id) DO UPDATE SET
                    source_edit_time = excluded.source_edit_time,
                    outcome = excluded.outcome,
                    attempted_at = excluded.attempted_at,
                    retry_after = excluded.retry_after
                """,
                (file_id, source_edit_time, outcome, now, now + delay, file_id),
            )

    def delete_empty_content(self) -> list[str]:
        """Drop stale empty caches (no transcript/summary/outline) so they
        re-fetch. Returns the cleared file ids."""
        with self._connect() as conn:
            ids = [
                r[0]
                for r in conn.execute(
                    """
                    SELECT file_id FROM file_content
                     WHERE COALESCE(length(transcript), 0) <= 2
                       AND COALESCE(length(summary_md), 0) = 0
                       AND COALESCE(length(outline), 0) <= 2
                    """
                ).fetchall()
            ]
            for fid in ids:
                conn.execute("DELETE FROM file_content WHERE file_id = ?", (fid,))
                if self._fts_ok:
                    conn.execute("DELETE FROM recording_fts WHERE file_id = ?", (fid,))
        return ids

    def get_content_row(self, file_id: str) -> sqlite3.Row | None:
        with self._connect() as conn:
            return conn.execute(
                "SELECT * FROM file_content WHERE file_id = ?", (file_id,)
            ).fetchone()

    def files_without_content(
        self, *, now: int | None = None, include_deferred: bool = False
    ) -> list[sqlite3.Row]:
        """Uncached files whose latest attempted revision is due for a retry.

        ``include_deferred`` bypasses attempt cooldowns for an explicit retry;
        it never includes cached or trashed files.
        """
        if now is None:
            now = int(time.time())
        with self._connect() as conn:
            return list(
                conn.execute(
                    """
                    SELECT f.id, f.edit_time FROM files AS f
                     WHERE f.is_trash = 0
                       AND NOT EXISTS (SELECT 1 FROM file_content WHERE file_id = f.id)
                       AND (? OR NOT EXISTS (
                           SELECT 1 FROM content_fetch_attempts AS attempt
                            WHERE attempt.file_id = f.id
                              AND attempt.source_edit_time IS f.edit_time
                              AND attempt.retry_after > ?
                       ))
                     ORDER BY f.edit_time DESC
                    """,
                    (include_deferred, now),
                )
            )

    # ---------- note metadata / tags ----------

    def upsert_note_metadata(
        self,
        *,
        file_id: str,
        now: int,
        title: str | None = None,
        description: str | None = None,
        note_type: str | None = None,
        status: str | None = None,
        usage_status: str | None = None,
        category: str | None = None,
        folder_id: str | None = None,
        folder_name: str | None = None,
        vault_path: Path | str | None = None,
        draft_path: Path | str | None = None,
        final_note_path: Path | str | None = None,
        metadata: dict | None = None,
        generated_at: int | None = None,
    ) -> None:
        """Insert or update note metadata.

        For every COALESCE'd column, passing None means "leave unchanged" on an
        existing row (the new value only applies when non-None). Use
        update_usage_status / update_note_folder for explicit overwrites.
        """
        metadata_json = (
            json.dumps(metadata, ensure_ascii=False, indent=2, sort_keys=True)
            if metadata is not None
            else None
        )
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO note_metadata
                    (file_id, title, description, note_type, status, usage_status,
                     category, folder_id, folder_name, vault_path, draft_path,
                     final_note_path, metadata_json, generated_at, updated_at)
                VALUES (?, ?, ?, ?, COALESCE(?, 'unread'), COALESCE(?, 'unused'),
                        ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(file_id) DO UPDATE SET
                    title = COALESCE(excluded.title, title),
                    description = COALESCE(excluded.description, description),
                    note_type = COALESCE(excluded.note_type, note_type),
                    status = COALESCE(?, status),
                    usage_status = COALESCE(?, usage_status),
                    category = COALESCE(excluded.category, category),
                    folder_id = COALESCE(excluded.folder_id, folder_id),
                    folder_name = COALESCE(excluded.folder_name, folder_name),
                    vault_path = COALESCE(excluded.vault_path, vault_path),
                    draft_path = COALESCE(excluded.draft_path, draft_path),
                    final_note_path = COALESCE(excluded.final_note_path, final_note_path),
                    metadata_json = COALESCE(excluded.metadata_json, metadata_json),
                    generated_at = COALESCE(excluded.generated_at, generated_at),
                    updated_at = excluded.updated_at
                """,
                (
                    file_id,
                    title,
                    description,
                    note_type,
                    status,
                    usage_status,
                    category,
                    folder_id,
                    folder_name,
                    str(vault_path) if vault_path else None,
                    str(draft_path) if draft_path else None,
                    str(final_note_path) if final_note_path else None,
                    metadata_json,
                    generated_at,
                    now,
                    status,
                    usage_status,
                ),
            )

    def update_note_folder(
        self,
        file_id: str,
        *,
        folder_id: str | None,
        folder_name: str | None,
        now: int,
    ) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                UPDATE note_metadata
                   SET folder_id = ?,
                       folder_name = ?,
                       updated_at = ?
                 WHERE file_id = ?
                """,
                (folder_id, folder_name, now, file_id),
            )

    def update_usage_status(self, file_id: str, usage_status: str, *, now: int) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO note_metadata (file_id, status, usage_status, updated_at)
                VALUES (?, 'unread', ?, ?)
                ON CONFLICT(file_id) DO UPDATE SET
                    usage_status = excluded.usage_status,
                    updated_at = excluded.updated_at
                """,
                (file_id, usage_status, now),
            )

    def files_for_classification(
        self,
        *,
        include_filed: bool = False,
        limit: int | None = None,
    ) -> list[sqlite3.Row]:
        where = "f.is_trash = 0"
        if not include_filed:
            where += " AND f.id NOT IN (SELECT file_id FROM file_folders)"
        sql = f"""
            SELECT f.*, fc.title, fc.keywords, fc.summary_md, fc.summary_extra
              FROM files f
              LEFT JOIN file_content fc ON fc.file_id = f.id
             WHERE {where}
             ORDER BY COALESCE(f.start_time, f.edit_time * 1000) DESC
        """
        params: list[int] = []
        if limit:
            sql += " LIMIT ?"
            params.append(int(limit))
        with self._connect() as conn:
            return list(conn.execute(sql, params))

    def files_for_auto_metadata(
        self,
        *,
        fetched_after: int | None = None,
    ) -> list[sqlite3.Row]:
        """Candidates for automatic metadata generation.

        Cheap SQL prefilter only: has transcript/summary content, and either
        no successful generation yet or content refetched since. The caller
        does the precise source-hash / backoff filtering in Python.
        """
        sql = """
            SELECT f.id AS file_id, fc.transcript, fc.summary_md,
                   fc.summary_extra, fc.fetched_at,
                   nm.generated_at, nm.metadata_json
              FROM files f
              JOIN file_content fc ON fc.file_id = f.id
              LEFT JOIN note_metadata nm ON nm.file_id = f.id
             WHERE f.is_trash = 0
               AND (COALESCE(fc.transcript, '') != ''
                    OR COALESCE(fc.summary_md, '') != '')
               AND (nm.generated_at IS NULL OR fc.fetched_at > nm.generated_at)
        """
        params: list[int] = []
        if fetched_after is not None:
            sql += " AND fc.fetched_at >= ?"
            params.append(int(fetched_after))
        sql += " ORDER BY fc.fetched_at DESC"
        with self._connect() as conn:
            return list(conn.execute(sql, params))

    # ---------- reuse marks (content-repurposing checks) ----------

    def set_reuse(
        self,
        file_id: str,
        channel: str,
        *,
        status: str = "flagged",
        note: str | None = None,
        now: int,
    ) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO note_reuse (file_id, channel, status, note, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(file_id, channel) DO UPDATE SET
                    status = excluded.status,
                    note = COALESCE(excluded.note, note),
                    updated_at = excluded.updated_at
                """,
                (file_id, channel, status, note, now),
            )

    def clear_reuse(self, file_id: str, channel: str | None = None) -> int:
        with self._connect() as conn:
            if channel:
                cur = conn.execute(
                    "DELETE FROM note_reuse WHERE file_id = ? AND channel = ?",
                    (file_id, channel),
                )
            else:
                cur = conn.execute("DELETE FROM note_reuse WHERE file_id = ?", (file_id,))
            return cur.rowcount

    def list_reuse(self, file_id: str) -> list[sqlite3.Row]:
        with self._connect() as conn:
            return list(
                conn.execute(
                    "SELECT * FROM note_reuse WHERE file_id = ? ORDER BY channel",
                    (file_id,),
                )
            )

    def query_reuse(
        self, *, channel: str | None = None, status: str | None = None
    ) -> list[sqlite3.Row]:
        """All reuse marks (joined with file title) for 'what material do I
        have for channel X' queries."""
        sql = """
            SELECT r.*, f.filename, f.start_time, f.edit_time
              FROM note_reuse r
              JOIN files f ON f.id = r.file_id
             WHERE f.is_trash = 0
        """
        params: list[str] = []
        if channel:
            sql += " AND r.channel = ?"
            params.append(channel)
        if status:
            sql += " AND r.status = ?"
            params.append(status)
        sql += " ORDER BY r.updated_at DESC"
        with self._connect() as conn:
            return list(conn.execute(sql, params))

    # ---------- dual-transcribe pipeline state ----------

    def get_dual(self, file_id: str) -> sqlite3.Row | None:
        with self._connect() as conn:
            return conn.execute(
                "SELECT * FROM dual_pipeline WHERE file_id = ?", (file_id,)
            ).fetchone()

    def upsert_dual(
        self,
        file_id: str,
        *,
        now: int,
        status: str | None = None,
        speaker_proposal: str | None = None,
        speaker_map: str | None = None,
        vault_path: str | None = None,
        error: str | None = None,
    ) -> None:
        """None = leave unchanged — except `error`, which is always set to the
        given value so every state transition clears a stale error."""
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO dual_pipeline
                    (file_id, status, speaker_proposal, speaker_map, vault_path,
                     error, updated_at)
                VALUES (?, COALESCE(?, 'marked'), ?, ?, ?, ?, ?)
                ON CONFLICT(file_id) DO UPDATE SET
                    status = COALESCE(excluded.status, status),
                    speaker_proposal = COALESCE(excluded.speaker_proposal, speaker_proposal),
                    speaker_map = COALESCE(excluded.speaker_map, speaker_map),
                    vault_path = COALESCE(excluded.vault_path, vault_path),
                    error = excluded.error,
                    updated_at = excluded.updated_at
                """,
                (
                    file_id,
                    status,
                    speaker_proposal,
                    speaker_map,
                    vault_path,
                    error,
                    now,
                ),
            )

    def delete_dual(self, file_id: str) -> None:
        with self._connect() as conn:
            conn.execute("DELETE FROM dual_pipeline WHERE file_id = ?", (file_id,))

    def list_dual(self) -> list[sqlite3.Row]:
        with self._connect() as conn:
            return list(conn.execute("SELECT * FROM dual_pipeline ORDER BY updated_at DESC"))

    def get_note_metadata(self, file_id: str) -> sqlite3.Row | None:
        with self._connect() as conn:
            return conn.execute(
                "SELECT * FROM note_metadata WHERE file_id = ?", (file_id,)
            ).fetchone()

    def tag_counts(self, *, include_trash: bool = False) -> list[tuple[str, int]]:
        """All tags with how many (non-trash) files carry each, busiest first."""
        trash = "" if include_trash else "JOIN files f ON f.id = nt.file_id AND f.is_trash = 0"
        with self._connect() as conn:
            rows = conn.execute(
                f"""
                SELECT nt.tag AS tag, COUNT(DISTINCT nt.file_id) AS n
                  FROM note_tags nt
                  {trash}
                 GROUP BY nt.tag
                 ORDER BY n DESC, nt.tag COLLATE NOCASE
                """
            ).fetchall()
        return [(r["tag"], int(r["n"])) for r in rows]

    def file_ids_with_tag(self, tag: str) -> set[str]:
        with self._connect() as conn:
            return {
                r[0] for r in conn.execute("SELECT file_id FROM note_tags WHERE tag = ?", (tag,))
            }

    def list_note_tags(self, file_id: str) -> list[sqlite3.Row]:
        with self._connect() as conn:
            return list(
                conn.execute(
                    """
                    SELECT tag, source, created_at
                      FROM note_tags
                     WHERE file_id = ?
                     ORDER BY CASE source
                                WHEN 'manual' THEN 0
                                WHEN 'ai' THEN 1
                                WHEN 'auto' THEN 2
                                ELSE 3
                              END,
                              tag COLLATE NOCASE
                    """,
                    (file_id,),
                )
            )

    def add_note_tags(
        self,
        file_id: str,
        raw_tags: list[str],
        *,
        source: str = "manual",
        now: int,
    ) -> list[str]:
        tags = normalize_tags(raw_tags)
        if not tags:
            return []
        # A tag the user adds by hand becomes `manual` even if an earlier
        # ai/auto pass already inserted it — otherwise the next regeneration
        # would delete the user's tag.
        conflict = "DO UPDATE SET source = 'manual'" if source == "manual" else "DO NOTHING"
        with self._connect() as conn:
            conn.executemany(
                f"""
                INSERT INTO note_tags (file_id, tag, source, created_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(file_id, tag) {conflict}
                """,
                [(file_id, tag, source, now) for tag in tags],
            )
        return tags

    def replace_generated_note_tags(
        self,
        file_id: str,
        raw_tags: list[str],
        *,
        source: str,
        now: int,
    ) -> list[str]:
        tags = normalize_tags(raw_tags)
        with self._connect() as conn:
            conn.execute(
                "DELETE FROM note_tags WHERE file_id = ? AND source IN ('ai', 'auto')",
                (file_id,),
            )
            if tags:
                conn.executemany(
                    """
                    INSERT INTO note_tags (file_id, tag, source, created_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(file_id, tag) DO NOTHING
                    """,
                    [(file_id, tag, source, now) for tag in tags],
                )
        return tags

    def remove_note_tags(self, file_id: str, raw_tags: list[str]) -> list[str]:
        tags = normalize_tags(raw_tags)
        if not tags:
            return []
        with self._connect() as conn:
            conn.executemany(
                "DELETE FROM note_tags WHERE file_id = ? AND tag = ?",
                [(file_id, tag) for tag in tags],
            )
        return tags

    def upsert_note_reference(
        self,
        *,
        file_id: str,
        path: Path | str,
        kind: str,
        title: str | None = None,
        now: int,
    ) -> None:
        """Record a note written for `file_id`. A `draft` (a note found by
        meeting-note's id scan) never relabels a row of a more specific kind:
        a `vault-send` row turned `draft` would hide that send from the
        duplicate check."""
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO note_references (file_id, path, kind, title, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(file_id, path) DO UPDATE SET
                    kind = excluded.kind,
                    title = COALESCE(excluded.title, title),
                    updated_at = excluded.updated_at
                WHERE excluded.kind != 'draft' OR note_references.kind = 'draft'
                """,
                (file_id, str(path), kind, title, now),
            )

    def list_note_references(self, file_id: str, *, kind: str | None = None) -> list[sqlite3.Row]:
        """Notes written for `file_id`, newest first; only one `kind` when given."""
        sql = """
            SELECT path, kind, title, updated_at
              FROM note_references
             WHERE file_id = ?
        """
        params: list[str] = [file_id]
        if kind is not None:
            sql += " AND kind = ?"
            params.append(kind)
        sql += " ORDER BY updated_at DESC"
        with self._connect() as conn:
            return list(conn.execute(sql, params))

    # ---------- speakers (saved list) ----------

    def add_speaker(self, *, name: str, is_self: bool = False, now: int) -> int:
        with self._connect() as conn:
            cur = conn.execute(
                """INSERT INTO speakers (name, is_self, created_at)
                   VALUES (?, ?, ?)
                   ON CONFLICT(name) DO UPDATE SET is_self = excluded.is_self
                   RETURNING id""",
                (name, 1 if is_self else 0, now),
            )
            row = cur.fetchone()
            return int(row[0]) if row else 0

    def list_speakers(self) -> list[sqlite3.Row]:
        with self._connect() as conn:
            return list(
                conn.execute(
                    "SELECT id, name, is_self, notes FROM speakers "
                    "ORDER BY is_self DESC, name COLLATE NOCASE"
                )
            )

    def delete_speaker(self, speaker_id: int) -> None:
        with self._connect() as conn:
            conn.execute("DELETE FROM speakers WHERE id = ?", (speaker_id,))

    # ---------- cmds transcripts ----------

    def get_cmds_transcript(self, file_id: str) -> sqlite3.Row | None:
        with self._connect() as conn:
            return conn.execute(
                """SELECT * FROM cmds_transcripts WHERE file_id = ?
                    ORDER BY fetched_at DESC LIMIT 1""",
                (file_id,),
            ).fetchone()

    def update_cmds_segments(
        self, file_id: str, model: str, segments_json: str, *, now: int
    ) -> None:
        with self._connect() as conn:
            conn.execute(
                """UPDATE cmds_transcripts
                      SET segments = ?, fetched_at = ?
                    WHERE file_id = ? AND model = ?""",
                (segments_json, now, file_id, model),
            )

    def save_cmds_transcript(
        self,
        *,
        file_id: str,
        model: str,
        language: str | None,
        text: str,
        segments_json: str,
        now: int,
    ) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO cmds_transcripts
                    (file_id, model, language, text, segments, fetched_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(file_id, model) DO UPDATE SET
                    language = excluded.language,
                    text = excluded.text,
                    segments = excluded.segments,
                    fetched_at = excluded.fetched_at
                """,
                (file_id, model, language, text, segments_json, now),
            )

    def files_missing_folder_link(self) -> list[sqlite3.Row]:
        """Files whose folder assignment has never been recorded.

        We check based on `file_content` cache absence as a proxy — once content
        is fetched, folder ids are saved alongside it. For untouched files we
        still want to reflect folder membership in the sidebar, so this lets
        the basic `sync` opportunistically pull folder ids for un-cached files.
        """
        with self._connect() as conn:
            return list(
                conn.execute("""
                SELECT id FROM files
                 WHERE is_trash = 0
                   AND id NOT IN (SELECT file_id FROM file_folders)
                   AND id NOT IN (SELECT file_id FROM file_content)
                 ORDER BY edit_time DESC
                 LIMIT 30
            """)
            )
