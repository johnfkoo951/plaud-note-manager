"""Plaud 4.0 ("Plaud Intelligence") implementations behind `PlaudClient`.

`PlaudClient` keeps its public methods; when the account answers the old API
with "Account migrated to 4.0" it switches to these. Endpoint shapes were read
from the 4.0 web bundle (web-static.plaud.ai/plaud-web/prod, 2026-12-11) and
checked live:

    GET    /file-app/v4/recordings/all            cursor list of every recording
    GET    /file-app/v4/folders/children          child nodes (node_id=root|<folder>)
    GET    /file-app/v4/folders/content           scope=trash lists the trash
    GET    /file-app/v4/files/detail/{file_id}    node + meta + content objects
    GET    /file-app/v4/files/contents/{content}  one object's body (json/markdown)
    PATCH  /file-app/v4/files/update/content/{file_id}
    POST   /file-app/v4/download/audio            {file_id, format:"mp3"} -> url
    POST   /file-app/v4/nodes/folder | nodes/move | nodes/restore
    PATCH  /file-app/v4/nodes/rename/{node_id}
    DELETE /file-app/v4/nodes/trash

Every node write carries the node's `origin_version` (its `version_ms`); a
stale one is refused with -1800313 and is retried once with a fresh version.
"""

from __future__ import annotations

import json
import logging
import time
from typing import TYPE_CHECKING, Any, Callable

from pydantic import ValidationError

from .models import (
    FileContent,
    FileListPage,
    Folder,
    OutlineItem,
    PlaudFile,
    SummaryBlock,
    TranscriptSegment,
)
from .plaud_ids import (
    ROOT_NODE_ID,
    SYSTEM_FOLDER_NORMAL,
    SYSTEM_FOLDER_RECORDINGS,
    VERSION_CONFLICT_STATUS,
    legacy_node_ids,
    local_file_id,
    local_folder_id,
    local_id_from_node,
    v4_file_id,
    v4_folder_id,
)

if TYPE_CHECKING:  # pragma: no cover
    import httpx

logger = logging.getLogger(__name__)

V4 = "/file-app/v4"
PAGE_SIZE = 200
# The mp3 export is usually ready at once; a fresh one may take a few seconds.
MP3_POLL_SECONDS = (1.0, 2.0, 3.0, 4.0, 5.0, 5.0)


def hotword_language(word: str) -> str:
    """Plaud wants a language on every hotword. Hangul anywhere → "ko",
    kana → "ja", otherwise "en" (the web's own fallback)."""
    if any("\uac00" <= ch <= "\ud7a3" or "\u1100" <= ch <= "\u11ff" for ch in word):
        return "ko"
    if any("\u3040" <= ch <= "\u30ff" for ch in word):
        return "ja"
    return "en"


def _api_error(message: str, status: object = None):
    from .client import PlaudAPIError

    return PlaudAPIError(message, api_status=status)  # type: ignore[arg-type]


class PlaudV4Mixin:
    """Mixed into `PlaudClient`; relies on its request helpers."""

    _request: Callable[..., "httpx.Response"]
    _get_json: Callable[..., dict[str, Any]]
    _post_json: Callable[..., dict[str, Any]]
    _patch_json: Callable[..., dict[str, Any]]
    _delete_json: Callable[..., dict[str, Any]]

    def _v4_init_cache(self) -> None:
        self._v4_recordings: list[dict[str, Any]] | None = None
        self._v4_trash: list[PlaudFile] | None = None
        self._v4_root: list[dict[str, Any]] | None = None
        self._v4_children: dict[str, list[dict[str, Any]]] = {}

    def _v4_children_of(self, parent: str, *, refresh: bool = False) -> list[dict[str, Any]]:
        if refresh or parent not in self._v4_children:
            self._v4_children[parent] = self._v4_pages(f"{V4}/folders/children", node_id=parent)
        return self._v4_children[parent]

    # ---------- listing ----------

    def _v4_pages(self, path: str, **query: Any) -> list[dict[str, Any]]:
        items: list[dict[str, Any]] = []
        cursor: str | None = None
        seen_cursors: set[str] = set()
        while True:
            params = dict(query, page_size=PAGE_SIZE)
            if cursor:
                params["cursor"] = cursor
            data = self._get_json(path, **params).get("data") or {}
            page = data.get("items")
            if not isinstance(page, list):
                raise _api_error(f"Plaud 4.0 list response for {path} missing 'items'")
            items.extend(page)
            cursor = data.get("next_cursor") or None
            if not cursor:
                return items
            if cursor in seen_cursors:
                raise _api_error(f"Plaud repeated a page cursor for {path}")
            seen_cursors.add(cursor)

    def _v4_all_recordings(self) -> list[dict[str, Any]]:
        if self._v4_recordings is None:
            self._v4_recordings = self._v4_pages(f"{V4}/recordings/all")
        return self._v4_recordings

    @staticmethod
    def _v4_folder_of(folder: dict[str, Any] | None) -> str | None:
        """Local folder id for a v4 parent_folder/display_folder; '' = unfiled."""
        if not isinstance(folder, dict) or not folder.get("folder_id"):
            return None
        if folder.get("system_folder_type", SYSTEM_FOLDER_NORMAL) != SYSTEM_FOLDER_NORMAL:
            return ""  # Recordings / Import / Welcome are the app's Unfiled
        return local_folder_id(str(folder["folder_id"]))

    def _v4_recording_to_file(self, item: dict[str, Any]) -> PlaudFile:
        updated = item.get("updated_at_show_ms") or item.get("version_ms")
        return PlaudFile(
            id=local_file_id(str(item["file_id"])),
            filename=item.get("name"),
            duration=float(item["duration_ms"]) if item.get("duration_ms") is not None else None,
            edit_time=int(updated) // 1000 if updated else None,
            start_time=item.get("created_at_show_ms"),
            folder_id=self._v4_folder_of(item.get("parent_folder")),
        )

    def _v4_trash_files(self) -> list[PlaudFile]:
        if self._v4_trash is not None:
            return self._v4_trash
        files: list[PlaudFile] = []
        for node in self._v4_pages(f"{V4}/folders/content", scope="trash"):
            node_id = str(node.get("node_id") or "")
            file_id = node.get("file_id") or ""
            local = local_id_from_node(node_id)
            if not local and file_id:
                local = local_file_id(str(file_id))
            if not local and node.get("type") == 1 and node.get("child_count") == 1:
                # A post-migration wrapper: its one child is the recording.
                children = self._v4_pages(f"{V4}/folders/children", node_id=node_id)
                rec = next((c for c in children if c.get("file_id")), None)
                local = local_file_id(str(rec["file_id"])) if rec else None
            if not local:
                continue  # a trashed user folder or artifact, not a recording
            updated = node.get("updated_at_show_ms") or node.get("version_ms")
            files.append(
                PlaudFile(
                    id=local,
                    filename=node.get("name"),
                    duration=float(node["duration_ms"]) if node.get("duration_ms") else None,
                    edit_time=int(updated) // 1000 if updated else None,
                    start_time=node.get("created_at_show_ms") or None,
                )
            )
        self._v4_trash = files
        return files

    def _v4_list_files(
        self, *, limit: int = 20, skip: int = 0, is_trash: int = 0, sort_by: str = "edit_time"
    ) -> FileListPage:
        if is_trash:
            files = list(self._v4_trash_files())
        else:
            files = [self._v4_recording_to_file(i) for i in self._v4_all_recordings()]
        key = "start_time" if sort_by == "start_time" else "edit_time"
        files.sort(key=lambda f: getattr(f, key) or 0, reverse=True)
        return FileListPage(total=len(files), items=files[skip : skip + limit])

    # ---------- detail / content ----------

    def _v4_detail(self, file_id: str) -> dict[str, Any]:
        data = self._get_json(f"{V4}/files/detail/{v4_file_id(file_id)}").get("data")
        if not isinstance(data, dict) or not isinstance(data.get("node"), dict):
            raise _api_error(f"Plaud 4.0 detail for {file_id} has no node")
        return data

    def _v4_content_text(self, content_id: str) -> str:
        resp = self._request("GET", f"{V4}/files/contents/{content_id}")
        text = resp.text
        if text.lstrip().startswith("{"):
            try:
                body = json.loads(text)
            except ValueError:
                body = None
            if isinstance(body, dict) and body.get("status") not in (None, 0, "0"):
                raise _api_error(
                    f"Plaud API error ({body.get('status')}): {body.get('msg') or 'content unavailable'}",
                    body.get("status"),
                )
        return text

    @staticmethod
    def _v4_object(detail: dict[str, Any], object_type: str) -> dict[str, Any] | None:
        return next(
            (
                o
                for o in detail.get("objects") or []
                if o.get("object_type") == object_type and o.get("content_id")
            ),
            None,
        )

    def _v4_json_object(self, detail: dict[str, Any], object_type: str) -> Any:
        obj = self._v4_object(detail, object_type)
        return json.loads(self._v4_content_text(obj["content_id"])) if obj else None

    def _v4_wrapper_notes(self, detail: dict[str, Any]) -> list[SummaryBlock]:
        """Markdown artifacts saved next to the recording (the old multi-notes)."""
        node = detail["node"]
        wrapper = node.get("parent_id")
        if not wrapper:
            return []
        blocks: list[SummaryBlock] = []
        for child in self._v4_pages(f"{V4}/folders/children", node_id=wrapper):
            if child.get("type") != 2 or child.get("node_id") == node.get("node_id"):
                continue
            if str(child.get("file_type") or "").upper() not in ("MD", "MARKDOWN"):
                continue
            artifact = self._v4_detail(str(child["file_id"]))
            obj = self._v4_object(artifact, "MD")
            if obj:
                blocks.append(
                    SummaryBlock(
                        kind="sum_multi_note",
                        title=child.get("name"),
                        body_md=self._v4_content_text(obj["content_id"]),
                    )
                )
        return blocks

    def _v4_file_content(self, file_id: str) -> FileContent:
        detail = self._v4_detail(file_id)
        node = detail["node"]
        meta = detail.get("meta") or {}
        transcript: list[TranscriptSegment] = []
        outline: list[OutlineItem] = []
        summaries: list[SummaryBlock] = []
        try:
            raw = self._v4_json_object(detail, "TRANSCRIPT")
            if isinstance(raw, list):
                transcript = [TranscriptSegment(**s) for s in raw]
        except (json.JSONDecodeError, ValidationError) as exc:
            logger.warning("skipping malformed transcript for %s: %s", file_id, exc)
        try:
            raw = self._v4_json_object(detail, "OUTLINE")
            if isinstance(raw, list):
                outline = [OutlineItem(**s) for s in raw]
        except (json.JSONDecodeError, ValidationError) as exc:
            logger.warning("skipping malformed outline for %s: %s", file_id, exc)
        summary = self._v4_object(detail, "SUMMARY")
        if summary:
            summaries.append(
                SummaryBlock(
                    kind="auto_sum_note",
                    title="Summary",
                    body_md=self._v4_content_text(summary["content_id"]),
                )
            )
        summaries.extend(self._v4_wrapper_notes(detail))
        folder = self._v4_folder_of(node.get("display_folder"))
        keywords = meta.get("keywords")
        return FileContent(
            file_id=file_id,
            title=node.get("name"),
            transcript=transcript,
            outline=outline,
            summaries=summaries,
            keywords=[str(k) for k in keywords] if isinstance(keywords, list) else [],
            folder_ids=[folder] if folder else [],
        )

    # ---------- audio ----------

    def _v4_temp_url(self, file_id: str) -> str:
        """mp3 first (AVPlayer cannot play the ogg/opus original)."""
        payload = {"file_id": v4_file_id(file_id), "format": "mp3"}
        for delay in (0.0, *MP3_POLL_SECONDS):
            if delay:
                time.sleep(delay)
            data = self._post_json(f"{V4}/download/audio", payload).get("data") or {}
            if data.get("state") == "ready" and data.get("url"):
                return str(data["url"])
        detail = self._v4_detail(file_id)
        audio = self._v4_object(detail, "AUDIO")
        if audio and audio.get("content_url"):
            return str(audio["content_url"])
        raise _api_error(f"missing audio url for {file_id}")

    # ---------- folders ----------

    def _v4_root_nodes(self, *, refresh: bool = False) -> list[dict[str, Any]]:
        if self._v4_root is None or refresh:
            self._v4_root = self._v4_pages(f"{V4}/folders/children", node_id=ROOT_NODE_ID)
        return self._v4_root

    def _v4_system_folder(self, system_type: int) -> str:
        for node in self._v4_root_nodes():
            if node.get("type") == 1 and node.get("system_folder_type") == system_type:
                return str(node["node_id"])
        raise _api_error(f"Plaud 4.0 system folder {system_type} not found")

    def _v4_node(self, node_id: str) -> dict[str, Any]:
        """One node, read fresh.

        Listings (folders/children, recordings/all) trail writes by up to about
        a minute, so a version taken from them can be stale; this cannot.
        """
        item = (self._get_json(f"{V4}/nodes/{node_id}/item").get("data") or {}).get("item")
        if not isinstance(item, dict):
            raise _api_error(f"Plaud node {node_id} not found", -1800311)
        return item

    def _v4_node_version(self, node_id: str) -> int:
        return int(self._v4_node(node_id).get("version_ms") or 0)

    def _v4_list_folders(self) -> list[Folder]:
        return [
            Folder(
                id=local_folder_id(str(n["node_id"])),
                name=str(n.get("name") or ""),
                icon=n.get("icon") or None,
                color=n.get("color") or None,
            )
            for n in self._v4_root_nodes()
            if n.get("type") == 1 and n.get("system_folder_type") == SYSTEM_FOLDER_NORMAL
        ]

    def _v4_create_folder(
        self, name: str, *, color: str | None = None, icon: str | None = None
    ) -> Folder:
        payload: dict[str, Any] = {"name": name, "parent_node_id": ROOT_NODE_ID}
        if color:
            payload["color"] = color
        if icon:
            payload["icon"] = icon
        data = self._post_json(f"{V4}/nodes/folder", payload).get("data") or {}
        node = data.get("node") if isinstance(data.get("node"), dict) else data
        if isinstance(node, dict) and isinstance(node.get("items"), list) and node["items"]:
            node = node["items"][0]
        if not isinstance(node, dict) or not node.get("node_id"):
            raise _api_error("Plaud 4.0 folder create returned no node")
        self._v4_root = None
        return Folder(
            id=local_folder_id(str(node["node_id"])),
            name=str(node.get("name") or name),
            icon=node.get("icon") or icon,
            color=node.get("color") or color,
        )

    def _v4_with_version(
        self, write: Callable[[int], dict[str, Any]], version: int, fresh: Callable[[], int]
    ) -> dict[str, Any]:
        from .client import PlaudAPIError

        try:
            return write(version)
        except PlaudAPIError as exc:
            if exc.api_status != VERSION_CONFLICT_STATUS:
                raise
            return write(fresh())

    def _v4_rename_folder(
        self,
        folder_id: str,
        *,
        name: str | None = None,
        color: str | None = None,
        icon: str | None = None,
    ) -> None:
        node_id = v4_folder_id(folder_id)
        current = self._v4_node(node_id)
        payload = {
            "name": name or current.get("name"),
            "icon": icon if icon is not None else current.get("icon"),
            "color": color if color is not None else current.get("color"),
        }
        self._v4_with_version(
            lambda v: self._patch_json(
                f"{V4}/nodes/rename/{node_id}", {**payload, "origin_version": v}
            ),
            int(current.get("version_ms") or 0),
            lambda: self._v4_node_version(node_id),
        )
        self._v4_root = None

    def _v4_move(self, node_id: str, version: int, target: str) -> None:
        data = (
            self._post_json(
                f"{V4}/nodes/move",
                {
                    "target_node_id": target,
                    "items": [{"node_id": node_id, "origin_version": version}],
                    "enable_move_parent_to_trash": True,
                },
            ).get("data")
            or {}
        )
        failed = data.get("failed") or []
        if failed:
            first = failed[0] if isinstance(failed[0], dict) else {}
            raise _api_error(
                f"Plaud move failed: {first.get('error_message') or 'unknown'}",
                first.get("error_code"),
            )

    def _v4_delete_folder(self, folder_id: str) -> None:
        """Delete a folder but keep its recordings (moved to Unfiled first).

        The old API deleted only the tag; trashing a 4.0 folder would trash
        everything inside it, so the recordings are moved out beforehand.
        """
        node_id = v4_folder_id(folder_id)
        unfiled = self._v4_system_folder(SYSTEM_FOLDER_RECORDINGS)
        for child in self._v4_children_of(node_id, refresh=True):
            child_id = str(child["node_id"])
            fresh = self._v4_node(child_id)  # the listing may already be out of date
            if fresh.get("parent_id") != node_id:
                continue
            self._v4_with_version(
                lambda v, cid=child_id: self._v4_move(cid, v, unfiled) or {},
                int(fresh.get("version_ms") or 0),
                lambda cid=child_id: self._v4_node_version(cid),
            )
        self._v4_children.pop(node_id, None)
        self._v4_children.pop(unfiled, None)
        self._v4_with_version(
            lambda v: self._delete_json(
                f"{V4}/nodes/trash", {"items": [{"node_id": node_id, "origin_version": v}]}
            ),
            self._v4_node_version(node_id),
            lambda: self._v4_node_version(node_id),
        )
        self._v4_root = None

    # ---------- per-recording node writes ----------

    def _v4_recording_nodes(self, file_id: str) -> tuple[dict[str, Any], str]:
        """(recording node from detail, its wrapper node id)."""
        node = self._v4_detail(file_id)["node"]
        wrapper = node.get("parent_id") or (legacy_node_ids(file_id) or (None, None))[1]
        if not wrapper:
            raise _api_error(f"Plaud 4.0 recording {file_id} has no wrapper folder")
        return node, str(wrapper)

    def _v4_set_file_folders(self, file_id: str, folder_ids: list[str]) -> None:
        node, wrapper = self._v4_recording_nodes(file_id)
        current = (node.get("display_folder") or {}).get("folder_id")
        target = (
            v4_folder_id(folder_ids[0])
            if folder_ids
            else self._v4_system_folder(SYSTEM_FOLDER_RECORDINGS)
        )
        if current == target:
            return
        parent = str(current or ROOT_NODE_ID)
        self._v4_with_version(
            lambda v: self._v4_move(wrapper, v, target) or {},
            self._v4_node_version(wrapper),
            lambda: self._v4_node_version(wrapper),
        )
        self._v4_recordings = None
        self._v4_children.pop(parent, None)
        self._v4_children.pop(target, None)

    def _v4_rename_node(self, node_id: str, name: str, version: int) -> None:
        self._v4_with_version(
            lambda v: self._patch_json(
                f"{V4}/nodes/rename/{node_id}", {"name": name, "origin_version": v}
            ),
            version,
            lambda: self._v4_node_version(node_id),
        )

    def _v4_rename_file(self, file_id: str, name: str) -> None:
        """Rename the recording and, when it still carries the same title, its
        wrapper — the server syncs neither way (checked live 2026-12-12) and
        the web's folder views show the wrapper's name."""
        node, wrapper = self._v4_recording_nodes(file_id)
        old_name = node.get("name")
        self._v4_rename_node(str(node["node_id"]), name, int(node.get("version_ms") or 0))
        shell = self._v4_node(wrapper)
        if shell.get("name") == old_name and old_name != name:
            self._v4_rename_node(wrapper, name, int(shell.get("version_ms") or 0))
        self._v4_recordings = None
        self._v4_children.clear()

    # ---------- content writes ----------

    def _v4_update_object(
        self, file_id: str, object_type: str, content: str, *, replaced_speaker: bool = False
    ) -> None:
        def locate() -> dict[str, Any]:
            obj = self._v4_object(self._v4_detail(file_id), object_type)
            if obj is None:
                raise _api_error(f"no {object_type.lower()} on the Plaud server for {file_id}")
            return obj

        obj = locate()

        def write(version: int) -> dict[str, Any]:
            payload: dict[str, Any] = {
                "object_id": obj["object_id"],
                "content_id": obj["content_id"],
                "content": content,
                "origin_version": version,
            }
            if replaced_speaker:
                payload["has_replaced_speaker"] = True
            return self._patch_json(f"{V4}/files/update/content/{v4_file_id(file_id)}", payload)

        self._v4_with_version(
            write, int(obj.get("version_ms") or 0), lambda: int(locate().get("version_ms") or 0)
        )

    def _v4_raw_transcript(
        self, file_id: str, object_type: str = "TRANSCRIPT"
    ) -> list[dict[str, Any]]:
        raw = self._v4_json_object(self._v4_detail(file_id), object_type)
        return raw if isinstance(raw, list) else []

    def _v4_update_transcript(
        self,
        file_id: str,
        segments: list[dict[str, Any]],
        *,
        object_type: str = "TRANSCRIPT",
        replaced_speaker: bool = False,
    ) -> None:
        # Plaud Web sends has_replaced_speaker only from voiceprint labeling,
        # and the server refuses it on anything but TRANSCRIPT (-1800314).
        self._v4_update_object(
            file_id,
            object_type,
            json.dumps(segments, ensure_ascii=False),
            replaced_speaker=replaced_speaker and object_type == "TRANSCRIPT",
        )

    def _v4_rename_transcript_speakers(self, file_id: str, mapping: dict[str, str]) -> int:
        return int(self._v4_rename_speakers(file_id, mapping)["transcript"])

    def _v4_rename_speakers(
        self,
        file_id: str,
        mapping: dict[str, str],
        *,
        segment_start: int | None = None,
        summary: bool = True,
        report_names: bool = True,
    ) -> dict[str, Any]:
        """Rename speakers the way Plaud Web 4.0 does (see core.speaker_rename).

        All segments of each old name — or, with `segment_start`, the one
        segment starting there — in the transcript and the polished copy; the
        summary text too unless `summary` is off or only one segment changed;
        then the new names join the workspace's name list. Saved like the web:
        without has_replaced_speaker, which the web sets only for voiceprint
        labeling.
        """
        from .speaker_rename import (
            clean_mapping,
            rename_all,
            rename_at,
            replace_names_in_markdown,
            saved_names,
        )

        pairs = clean_mapping(mapping)
        if not pairs:
            return {"transcript": 0, "polished": 0, "summary": False, "names": []}
        if segment_start is not None and len(pairs) != 1:
            raise ValueError("one OLD=NEW pair renames a single segment")
        detail = self._v4_detail(file_id)
        if self._v4_object(detail, "TRANSCRIPT") is None:
            raise _api_error(f"no server transcript for {file_id}")

        def transform(segments: list[dict[str, Any]]) -> tuple[list[dict[str, Any]], int]:
            if segment_start is None:
                return rename_all(segments, pairs)
            [(old, new)] = pairs.items()
            return rename_at(segments, segment_start, old, new)

        result: dict[str, Any] = {"transcript": 0, "polished": 0, "summary": False, "names": []}
        before = self._v4_raw_transcript(file_id, "TRANSCRIPT")
        after, changed = transform(before)
        if changed:
            self._v4_update_transcript(file_id, after, replaced_speaker=False)
        result["transcript"] = changed
        if self._v4_object(detail, "POLISHED_TRANSCRIPT") is not None:
            polished, polished_changed = transform(
                self._v4_raw_transcript(file_id, "POLISHED_TRANSCRIPT")
            )
            if polished_changed:
                self._v4_update_transcript(
                    file_id, polished, object_type="POLISHED_TRANSCRIPT", replaced_speaker=False
                )
            result["polished"] = polished_changed
        summary_obj = self._v4_object(detail, "SUMMARY")
        if summary and segment_start is None and changed and summary_obj is not None:
            markdown = self._v4_content_text(str(summary_obj["content_id"]))
            rewritten = replace_names_in_markdown(markdown, pairs)
            if rewritten != markdown:
                self._v4_update_summary(file_id, rewritten)
                result["summary"] = True
        from .relabel import is_placeholder

        # Placeholders ("화자1", "Speaker 2") are not names worth suggesting.
        names = [n for n in saved_names(before, after, pairs) if not is_placeholder(n)]
        if report_names and names:
            try:
                self._v4_report_speaker_names(names)
                result["names"] = names
            except Exception as exc:  # suggestions are a convenience, not the rename
                logger.warning("could not report speaker names: %s", exc)
        return result

    # ---------- speaker name list (suggestions in Plaud's name box) ----------

    def _v4_speaker_names(self) -> list[dict[str, Any]]:
        data = self._get_json(f"{V4}/speaker/names", limit=500).get("data") or {}
        return [item for item in data.get("names") or [] if isinstance(item, dict)]

    def _v4_report_speaker_names(self, names: list[str]) -> None:
        now = int(time.time() * 1000)
        items = [{"name": name, "labeled_at": now} for name in names if name.strip()]
        for start in range(0, len(items), 50):
            self._post_json(f"{V4}/speaker/names", {"names": items[start : start + 50]})

    def _v4_delete_speaker_name(self, name: str) -> None:
        resp = self._request("DELETE", f"{V4}/speaker/names", params={"name": name})
        if resp.content:
            data = resp.json()
            if data.get("status") not in (0, "0", None):
                raise _api_error(
                    f"could not delete speaker name: {data.get('msg')}", data.get("status")
                )

    # ---------- trash ----------

    def _v4_trash_node_of(self, file_id: str) -> dict[str, Any] | None:
        """The node standing for this recording in the trash listing."""
        wanted = local_file_id(v4_file_id(file_id))
        for node in self._v4_pages(f"{V4}/folders/content", scope="trash"):
            node_id = str(node.get("node_id") or "")
            local = local_id_from_node(node_id) or (
                local_file_id(str(node["file_id"])) if node.get("file_id") else None
            )
            if not local and node.get("type") == 1 and node.get("child_count") == 1:
                children = self._v4_pages(f"{V4}/folders/children", node_id=node_id)
                rec = next((c for c in children if c.get("file_id")), None)
                local = local_file_id(str(rec["file_id"])) if rec else None
            if local == wanted:
                return node
        return None

    def _v4_forget_listings(self) -> None:
        self._v4_recordings = None
        self._v4_trash = None
        self._v4_children.clear()
        self._v4_root = None

    def _v4_trash_file(self, file_id: str) -> None:
        """Move a recording to Plaud's trash (its wrapper goes along, as on the web)."""
        node, _wrapper = self._v4_recording_nodes(file_id)
        node_id = str(node["node_id"])
        self._v4_with_version(
            lambda v: self._delete_json(
                f"{V4}/nodes/trash",
                {
                    "items": [{"node_id": node_id, "origin_version": v}],
                    "enable_move_parent_to_trash": True,
                },
            ),
            int(node.get("version_ms") or 0),
            lambda: self._v4_node_version(node_id),
        )
        self._v4_forget_listings()

    def _v4_trash_item_write(self, file_id: str, path: str, method: str) -> dict[str, Any]:
        node = self._v4_trash_node_of(file_id)
        if node is None:
            raise _api_error(f"{file_id} is not in Plaud's trash")
        node_id = str(node["node_id"])

        def write(version: int) -> dict[str, Any]:
            payload = {"items": [{"node_id": node_id, "origin_version": version}]}
            if method == "POST":
                return self._post_json(path, payload)
            return self._delete_json(path, payload)

        data = self._v4_with_version(
            write,
            int(node.get("version_ms") or 0),
            lambda: self._v4_node_version(node_id),
        )
        failed = (data.get("data") or {}).get("failed") if isinstance(data, dict) else None
        if failed:
            raise _api_error(f"Plaud refused {path.rsplit('/', 1)[-1]} for {file_id}: {failed}")
        self._v4_forget_listings()
        return data

    def _v4_restore_file(self, file_id: str) -> None:
        self._v4_trash_item_write(file_id, f"{V4}/nodes/restore", "POST")

    def _v4_purge_file(self, file_id: str) -> None:
        self._v4_trash_item_write(file_id, f"{V4}/nodes/delete", "DELETE")

    # ---------- hotwords (Plaud's transcription vocabulary) ----------

    def _v4_hotwords(self) -> list[dict[str, Any]]:
        items: list[dict[str, Any]] = []
        page = 1
        while True:
            data = self._get_json(f"{V4}/hotwords/list", page=page, page_size=500).get("data")
            batch = [i for i in (data or {}).get("items") or [] if isinstance(i, dict)]
            items.extend(batch)
            total = int((data or {}).get("total") or 0)
            if not batch or len(items) >= total or page >= 10:
                return items
            page += 1

    def _v4_add_hotwords(self, items: list[dict[str, str]]) -> dict[str, Any]:
        """Add hotwords as Plaud Web does: `language` is required (the web
        refuses an empty one), `replaced_word` only when there is a misheard
        spelling — an empty one is "invalid hotword param" (-1800602)."""
        clean = []
        for item in items:
            word = (item.get("word") or "").strip()
            if not word:
                continue
            entry: dict[str, str] = {
                "word": word,
                "language": (item.get("language") or "").strip() or hotword_language(word),
            }
            misheard = (item.get("replaced_word") or "").strip()
            if misheard:
                entry["replaced_word"] = misheard
            if item.get("reading"):
                entry["reading"] = str(item["reading"]).strip()
            clean.append(entry)
        added: list[Any] = []
        for start in range(0, len(clean), 100):
            data = self._post_json(f"{V4}/hotwords/add", {"items": clean[start : start + 100]})
            payload = data.get("data")
            if isinstance(payload, dict):
                added.extend(payload.get("items") or [])
        duplicated = sum(1 for i in added if isinstance(i, dict) and i.get("duplicated"))
        return {"requested": len(clean), "duplicated": duplicated, "items": added}

    def _v4_delete_hotwords(self, ids: list[str]) -> None:
        for start in range(0, len(ids), 100):
            self._post_json(f"{V4}/hotwords/delete", {"ids": ids[start : start + 100]})

    # ---------- read state ----------

    def _v4_ack_read(self, file_ids: list[str]) -> None:
        ids = [v4_file_id(fid) for fid in file_ids if fid]
        for start in range(0, len(ids), 100):
            self._post_json(f"{V4}/unread/files/ack", {"file_ids": ids[start : start + 100]})

    def _v4_update_summary(self, file_id: str, markdown: str) -> dict[str, Any]:
        self._v4_update_object(file_id, "SUMMARY", markdown)
        return {"status": 0}
