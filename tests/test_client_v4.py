"""Plaud 4.0 behind the unchanged `PlaudClient` API.

Response shapes mirror live captures from 2026-12-11 (ids shortened where the
prefix is all that matters).
"""

from __future__ import annotations

import json
from collections.abc import Callable
from typing import Any

import httpx
import pytest

from core import plaud_ids
from core.client import PlaudAPIError, PlaudClient
from core.config import PlaudConfig

LEGACY = "0123456789abcdef0123456789abcdef"
FOLDER = "fedcba9876543210fedcba9876543210"
NEW = "f_01a2000000007000a000000000000001"
UNFILED = "n_system_mem_x_1"
MIGRATED = {"status": -1800907, "msg": "Account migrated to 4.0. Please update and reinitialize."}


def ok(data: Any) -> dict[str, Any]:
    return {"status": 0, "data": data}


Handler = Callable[[httpx.Request], Any]


def make_client(routes: dict[str, Handler], *, api_version: str | None = None) -> tuple[PlaudClient, list[httpx.Request]]:
    """Route by "METHOD path"; a handler returns a JSON-able body or a Response."""
    calls: list[httpx.Request] = []

    def handle(request: httpx.Request) -> httpx.Response:
        calls.append(request)
        key = f"{request.method} {request.url.path}"
        handler = routes.get(key)
        if handler is None:
            raise AssertionError(f"unexpected request {key}")
        body = handler(request)
        if isinstance(body, httpx.Response):
            return body
        if isinstance(body, str):
            return httpx.Response(200, request=request, text=body)
        return httpx.Response(200, request=request, json=body)

    cfg = PlaudConfig(authorization="Bearer test", x_device_id="device")
    client = PlaudClient(cfg, api_version=api_version)
    client._client = httpx.Client(base_url=cfg.base_url, transport=httpx.MockTransport(handle))
    return client, calls


def recording(file_id: str, *, folder: dict[str, Any], name: str = "rec") -> dict[str, Any]:
    return {
        "file_id": file_id,
        "node_id": f"on_f_{LEGACY}" if file_id.startswith("of_") else "n_rec",
        "parent_id": f"on_w_{LEGACY}" if file_id.startswith("of_") else "n_wrap",
        "name": name,
        "duration_ms": 60500,
        "created_at_show_ms": 1796900000000,
        "updated_at_show_ms": 1796900420000,
        "parent_folder": folder,
        "status": 1,
        "version_ms": 1796900420000,
    }


USER_FOLDER = {"folder_id": f"on_fd_{FOLDER}", "name": "Team", "system_folder_type": 0}
RECORDINGS = {"folder_id": UNFILED, "name": "Recordings", "system_folder_type": 1}
ROOT = [
    {"node_id": UNFILED, "type": 1, "system_folder_type": 1, "name": "Recordings", "version_ms": 1},
    {"node_id": "n_system_mem_x_2", "type": 1, "system_folder_type": 2, "name": "Import", "version_ms": 1},
    {
        "node_id": f"on_fd_{FOLDER}",
        "type": 1,
        "system_folder_type": 0,
        "name": "Team",
        "icon": "e600",
        "color": "folder-color-purple",
        "version_ms": 77,
    },
]


def children(request: httpx.Request) -> dict[str, Any]:
    node = request.url.params.get("node_id")
    if node == "root":
        return ok({"items": ROOT, "next_cursor": ""})
    if node == f"on_fd_{FOLDER}":
        return ok({"items": [{"node_id": f"on_w_{LEGACY}", "type": 1, "version_ms": 55}], "next_cursor": ""})
    if node == UNFILED:
        return ok({"items": [{"node_id": f"on_w_{LEGACY}", "type": 1, "version_ms": 55}], "next_cursor": ""})
    if node == f"on_w_{LEGACY}":
        return ok(
            {
                "items": [
                    {"node_id": f"on_f_{LEGACY}", "type": 2, "file_id": f"of_{LEGACY}", "file_type": "REC"},
                    {"node_id": "n_note", "type": 2, "file_id": "f_note", "file_type": "MD", "name": "회의록"},
                ],
                "next_cursor": "",
            }
        )
    raise AssertionError(f"children of {node}")


def detail_for(file_id: str, *, folder: dict[str, Any] = USER_FOLDER) -> dict[str, Any]:
    if file_id == "f_note":
        return ok(
            {
                "node": {"node_id": "n_note", "parent_id": f"on_w_{LEGACY}", "name": "회의록"},
                "meta": {},
                "objects": [{"object_type": "MD", "object_id": "o_md", "content_id": "c_md", "version_ms": 3}],
            }
        )
    return ok(
        {
            "node": {
                "node_id": f"on_f_{LEGACY}",
                "parent_id": f"on_w_{LEGACY}",
                "name": "12-01 주간 회의",
                "version_ms": 1781400000000,
                "display_folder": folder,
            },
            "meta": {"keywords": ["AI"]},
            "objects": [
                {"object_type": "AUDIO", "object_id": "o_a", "content_id": "c_a", "content_url": "https://s3/x.ogg"},
                {"object_type": "TRANSCRIPT", "object_id": "o_t", "content_id": "c_t", "version_ms": 10},
                {"object_type": "POLISHED_TRANSCRIPT", "object_id": "o_p", "content_id": "c_p", "version_ms": 11},
                {"object_type": "SUMMARY", "object_id": "o_s", "content_id": "c_s", "version_ms": 12},
                {"object_type": "OUTLINE", "object_id": "o_o", "content_id": "c_o", "version_ms": 13},
            ],
        }
    )


CONTENTS = {
    "c_t": json.dumps(
        [{"segment_uid": "u1", "start_time": 510, "end_time": 9510, "content": "네", "speaker": "화자1", "original_speaker": "화자1"}],
        ensure_ascii=False,
    ),
    "c_p": json.dumps(
        [{"segment_uid": "u1", "start_time": 510, "end_time": 9510, "content": "네.", "speaker": "화자1"}],
        ensure_ascii=False,
    ),
    "c_s": "## Core Synopsis\n\n요약",
    "c_o": json.dumps([{"start_time": 510, "end_time": 88810, "topic": "논의"}], ensure_ascii=False),
    "c_md": "# 회의록 본문",
}


def detail_route(request: httpx.Request) -> dict[str, Any]:
    return detail_for(request.url.path.rsplit("/", 1)[-1].removeprefix("of_"))


def contents_route(request: httpx.Request) -> str:
    return CONTENTS[request.url.path.rsplit("/", 1)[-1]]


# ---------- generation switch ----------


def test_migrated_account_switches_to_v4_and_records_it() -> None:
    client, calls = make_client(
        {
            "GET /file/simple/web": lambda r: MIGRATED,
            "GET /file-app/v4/recordings/all": lambda r: ok(
                {"items": [recording(f"of_{LEGACY}", folder=USER_FOLDER), recording(NEW, folder=RECORDINGS)], "next_cursor": ""}
            ),
        }
    )

    page = client.list_files(limit=10)

    assert client.api_version == "v4"
    assert plaud_ids.read_api_version() == "v4"
    by_id = {f.id: f for f in page.items}
    assert set(by_id) == {LEGACY, NEW}  # migrated ids come back in legacy form
    assert by_id[LEGACY].folder_id == FOLDER
    assert by_id[NEW].folder_id == ""  # Recordings == Unfiled
    assert by_id[LEGACY].edit_time == 1796900420  # seconds, like the old API
    assert by_id[LEGACY].start_time == 1796900000000  # ms, like the old API
    assert by_id[LEGACY].duration == 60500.0
    assert page.total == 2
    assert [c.url.path for c in calls] == ["/file/simple/web", "/file-app/v4/recordings/all"]


def test_recorded_generation_skips_the_old_api() -> None:
    plaud_ids.record_api_version("v4")
    client, calls = make_client(
        {"GET /file-app/v4/recordings/all": lambda r: ok({"items": [], "next_cursor": ""})}
    )

    client.list_files(limit=1)

    assert [c.url.path for c in calls] == ["/file-app/v4/recordings/all"]


def test_migration_status_is_never_an_auth_rejection() -> None:
    client, _ = make_client({"GET /filetag/": lambda r: MIGRATED}, api_version="v3")
    with pytest.raises(PlaudAPIError) as excinfo:
        client._v3_list_folders()
    assert excinfo.value.api_status == -1800907
    assert excinfo.value.is_auth_rejection is False


def test_recordings_follow_cursor_pages() -> None:
    pages = {
        None: ok({"items": [recording(f"of_{LEGACY}", folder=USER_FOLDER)], "next_cursor": "c2"}),
        "c2": ok({"items": [recording(NEW, folder=RECORDINGS)], "next_cursor": ""}),
    }
    client, _ = make_client(
        {"GET /file-app/v4/recordings/all": lambda r: pages[r.url.params.get("cursor")]}, api_version="v4"
    )
    assert {f.id for f in client.list_files(limit=2000).items} == {LEGACY, NEW}


def test_trash_lists_wrappers_as_recordings() -> None:
    client, _ = make_client(
        {
            "GET /file-app/v4/folders/content": lambda r: ok(
                {
                    "items": [
                        {"node_id": f"on_w_{LEGACY}", "type": 1, "child_count": 1, "name": "old", "version_ms": 1782000000000},
                        {"node_id": "on_fd_" + FOLDER, "type": 1, "child_count": 4, "name": "trashed folder"},
                    ],
                    "next_cursor": "",
                }
            )
        },
        api_version="v4",
    )
    page = client.list_files(limit=10, is_trash=1)
    assert [(f.id, f.filename) for f in page.items] == [(LEGACY, "old")]


# ---------- content ----------


def test_file_content_reads_objects_and_wrapper_notes() -> None:
    client, _ = make_client(
        {
            f"GET /file-app/v4/files/detail/of_{LEGACY}": detail_route,
            "GET /file-app/v4/files/detail/f_note": detail_route,
            "GET /file-app/v4/folders/children": children,
            **{f"GET /file-app/v4/files/contents/{c}": contents_route for c in CONTENTS},
        },
        api_version="v4",
    )

    content = client.file_content(LEGACY)

    assert content.file_id == LEGACY
    assert content.title == "12-01 주간 회의"
    assert [(s.speaker, s.content) for s in content.transcript] == [("화자1", "네")]
    assert [o.topic for o in content.outline] == ["논의"]
    assert content.summary_md == "## Core Synopsis\n\n요약"
    assert content.summary_extra_md and "회의록 본문" in content.summary_extra_md[0]
    assert content.keywords == ["AI"]
    assert content.folder_ids == [FOLDER]


def test_temp_url_prefers_the_mp3_export() -> None:
    client, calls = make_client(
        {
            "POST /file-app/v4/download/audio": lambda r: ok(
                {"state": "ready", "url": "https://s3/x.mp3", "format": "mp3"}
            )
        },
        api_version="v4",
    )
    assert client.temp_url(LEGACY) == "https://s3/x.mp3"
    assert json.loads(calls[0].content) == {"file_id": f"of_{LEGACY}", "format": "mp3"}


# ---------- folders ----------


def test_list_folders_maps_ids_back_to_legacy() -> None:
    client, _ = make_client({"GET /file-app/v4/folders/children": children}, api_version="v4")
    folders = client.list_folders()
    assert [(f.id, f.name, f.color) for f in folders] == [(FOLDER, "Team", "folder-color-purple")]


WRAPPER_ITEM = {
    "node_id": f"on_w_{LEGACY}",
    "parent_id": f"on_fd_{FOLDER}",
    "name": "12-01 주간 회의",
    "version_ms": 56,
}
FOLDER_ITEM = {
    "node_id": f"on_fd_{FOLDER}",
    "parent_id": "root",
    "name": "Team",
    "icon": "e600",
    "color": "folder-color-purple",
    "version_ms": 77,
}


def item_routes(*items: dict[str, Any]) -> dict[str, Handler]:
    """Fresh single-node reads (the listings lag; versions come from here)."""
    return {
        f"GET /file-app/v4/nodes/{it['node_id']}/item": (lambda r, it=it: ok({"item": it}))
        for it in items
    }


def test_set_file_folders_moves_the_wrapper_with_its_fresh_version() -> None:
    moves: list[dict[str, Any]] = []
    client, _ = make_client(
        {
            f"GET /file-app/v4/files/detail/of_{LEGACY}": lambda r: detail_for(LEGACY, folder=RECORDINGS),
            "GET /file-app/v4/folders/children": children,
            **item_routes(WRAPPER_ITEM),
            "POST /file-app/v4/nodes/move": lambda r: moves.append(json.loads(r.content)) or ok({"items": [], "failed": []}),
        },
        api_version="v4",
    )

    client.set_file_folders(LEGACY, [FOLDER])

    assert moves == [
        {
            "target_node_id": f"on_fd_{FOLDER}",
            # 56 from nodes/{id}/item, not the lagging listing's 55
            "items": [{"node_id": f"on_w_{LEGACY}", "origin_version": 56}],
            "enable_move_parent_to_trash": True,
        }
    ]


def test_unfiling_targets_the_recordings_system_folder_and_retries_conflict() -> None:
    moves: list[dict[str, Any]] = []

    def move(request: httpx.Request) -> dict[str, Any]:
        moves.append(json.loads(request.content))
        if len(moves) == 1:
            return ok({"failed": [{"error_code": -1800313, "error_message": "node version conflict"}]})
        return ok({"items": [], "failed": []})

    client, _ = make_client(
        {
            f"GET /file-app/v4/files/detail/of_{LEGACY}": detail_route,
            "GET /file-app/v4/folders/children": children,
            **item_routes(WRAPPER_ITEM),
            "POST /file-app/v4/nodes/move": move,
        },
        api_version="v4",
    )

    client.set_file_folders(LEGACY, [])

    assert [m["target_node_id"] for m in moves] == [UNFILED, UNFILED]


def test_set_file_folders_is_a_no_op_when_already_there() -> None:
    client, calls = make_client(
        {f"GET /file-app/v4/files/detail/of_{LEGACY}": detail_route}, api_version="v4"
    )
    client.set_file_folders(LEGACY, [FOLDER])
    assert len(calls) == 1


def test_move_failure_is_reported() -> None:
    client, _ = make_client(
        {
            f"GET /file-app/v4/files/detail/of_{LEGACY}": lambda r: detail_for(LEGACY, folder=RECORDINGS),
            "GET /file-app/v4/folders/children": children,
            **item_routes(WRAPPER_ITEM),
            "POST /file-app/v4/nodes/move": lambda r: ok(
                {"failed": [{"error_code": -1800308, "error_message": "cyclic move"}]}
            ),
        },
        api_version="v4",
    )
    with pytest.raises(PlaudAPIError, match="cyclic move"):
        client.set_file_folders(LEGACY, [FOLDER])


def test_delete_folder_keeps_recordings_by_unfiling_them_first() -> None:
    log: list[tuple[str, dict[str, Any]]] = []
    client, _ = make_client(
        {
            "GET /file-app/v4/folders/children": children,
            **item_routes(WRAPPER_ITEM, FOLDER_ITEM),
            "POST /file-app/v4/nodes/move": lambda r: log.append(("move", json.loads(r.content))) or ok({"failed": []}),
            "DELETE /file-app/v4/nodes/trash": lambda r: log.append(("trash", json.loads(r.content))) or ok({}),
        },
        api_version="v4",
    )

    client.delete_folder(FOLDER)

    assert [kind for kind, _ in log] == ["move", "trash"]
    assert log[0][1]["target_node_id"] == UNFILED
    assert log[0][1]["items"] == [{"node_id": f"on_w_{LEGACY}", "origin_version": 56}]
    assert log[1][1] == {"items": [{"node_id": f"on_fd_{FOLDER}", "origin_version": 77}]}


def test_delete_folder_skips_children_the_listing_still_shows_after_they_left() -> None:
    log: list[str] = []
    moved_away = {**WRAPPER_ITEM, "parent_id": UNFILED}
    client, _ = make_client(
        {
            "GET /file-app/v4/folders/children": children,
            **item_routes(moved_away, FOLDER_ITEM),
            "POST /file-app/v4/nodes/move": lambda r: log.append("move") or ok({"failed": []}),
            "DELETE /file-app/v4/nodes/trash": lambda r: log.append("trash") or ok({}),
        },
        api_version="v4",
    )
    client.delete_folder(FOLDER)
    assert log == ["trash"]


def test_rename_folder_keeps_unchanged_icon_and_color() -> None:
    sent: list[dict[str, Any]] = []
    client, _ = make_client(
        {
            **item_routes(FOLDER_ITEM),
            f"PATCH /file-app/v4/nodes/rename/on_fd_{FOLDER}": lambda r: sent.append(json.loads(r.content)) or ok({}),
        },
        api_version="v4",
    )
    client.rename_folder(FOLDER, name="Team Sync")
    assert sent == [{"name": "Team Sync", "icon": "e600", "color": "folder-color-purple", "origin_version": 77}]


def test_rename_file_renames_the_recording_and_its_matching_wrapper() -> None:
    sent: list[tuple[str, dict[str, Any]]] = []

    def rename(request: httpx.Request) -> dict[str, Any]:
        sent.append((request.url.path.rsplit("/", 1)[-1][:5], json.loads(request.content)))
        return ok({})

    client, _ = make_client(
        {
            f"GET /file-app/v4/files/detail/of_{LEGACY}": detail_route,
            **item_routes(WRAPPER_ITEM),
            f"PATCH /file-app/v4/nodes/rename/on_f_{LEGACY}": rename,
            f"PATCH /file-app/v4/nodes/rename/on_w_{LEGACY}": rename,
        },
        api_version="v4",
    )
    client.rename_file(LEGACY, "새 제목")
    assert sent == [
        ("on_f_", {"name": "새 제목", "origin_version": 1781400000000}),
        ("on_w_", {"name": "새 제목", "origin_version": 56}),
    ]


def test_rename_file_leaves_a_differently_named_wrapper_alone() -> None:
    sent: list[str] = []
    client, _ = make_client(
        {
            f"GET /file-app/v4/files/detail/of_{LEGACY}": detail_route,
            **item_routes({**WRAPPER_ITEM, "name": "사용자가 붙인 묶음 이름"}),
            f"PATCH /file-app/v4/nodes/rename/on_f_{LEGACY}": lambda r: sent.append("file") or ok({}),
        },
        api_version="v4",
    )
    client.rename_file(LEGACY, "새 제목")
    assert sent == ["file"]


# ---------- content writes ----------


def test_speaker_rename_updates_transcript_and_polished_copy() -> None:
    patches: list[dict[str, Any]] = []
    names: list[dict[str, Any]] = []
    client, _ = make_client(
        {
            f"GET /file-app/v4/files/detail/of_{LEGACY}": detail_route,
            **{f"GET /file-app/v4/files/contents/{c}": contents_route for c in CONTENTS},
            f"PATCH /file-app/v4/files/update/content/of_{LEGACY}": lambda r: patches.append(json.loads(r.content)) or ok({"version_ms": 99}),
            "POST /file-app/v4/speaker/names": lambda r: names.append(json.loads(r.content)) or ok({}),
        },
        api_version="v4",
    )

    changed = client.rename_transcript_speakers(LEGACY, {"화자1": "진행자"})

    assert changed == 1
    # The summary here does not name 화자1, so only the two transcripts change.
    assert [p["object_id"] for p in patches] == ["o_t", "o_p"]
    # Plaud Web saves a plain rename without has_replaced_speaker (voiceprint
    # labeling only), and the server refuses it off TRANSCRIPT (-1800314).
    assert all("has_replaced_speaker" not in p for p in patches)
    assert [p["origin_version"] for p in patches] == [10, 11]
    assert names[0]["names"][0]["name"] == "진행자"
    segments = json.loads(patches[0]["content"])
    assert segments[0]["speaker"] == "진행자"
    assert segments[0]["original_speaker"] == "화자1"
    assert segments[0]["segment_uid"] == "u1"  # unknown fields round-trip


def test_note_edit_updates_the_summary_object() -> None:
    patches: list[dict[str, Any]] = []
    client, _ = make_client(
        {
            f"GET /file-app/v4/files/detail/of_{LEGACY}": detail_route,
            f"PATCH /file-app/v4/files/update/content/of_{LEGACY}": lambda r: patches.append(json.loads(r.content)) or ok({}),
        },
        api_version="v4",
    )
    client.update_note_info(
        file_id=LEGACY, note_id="ignored", note_type="auto_sum_note",
        note_content="## 새 요약", note_tab_name="Summary", note_title="t",
    )
    assert patches == [{"object_id": "o_s", "content_id": "c_s", "content": "## 새 요약", "origin_version": 12}]


# ---------- ids ----------


def test_id_mapping_round_trips() -> None:
    assert plaud_ids.v4_file_id(LEGACY) == f"of_{LEGACY}"
    assert plaud_ids.local_file_id(f"of_{LEGACY}") == LEGACY
    assert plaud_ids.v4_file_id(NEW) == NEW == plaud_ids.local_file_id(NEW)
    assert plaud_ids.v4_folder_id(FOLDER) == f"on_fd_{FOLDER}"
    assert plaud_ids.local_folder_id(f"on_fd_{FOLDER}") == FOLDER
    assert plaud_ids.local_id_from_node(f"on_w_{LEGACY}") == LEGACY
    assert plaud_ids.local_id_from_node("n_wrap") is None


def test_web_url_follows_the_recorded_generation() -> None:
    assert plaud_ids.web_file_url(LEGACY) == f"https://web.plaud.ai/file/{LEGACY}"
    plaud_ids.record_api_version("v4", "ws_a")
    assert plaud_ids.web_file_url(LEGACY) == f"https://web.plaud.ai/file/of_{LEGACY}"
    assert plaud_ids.read_api_version("ws_other") is None  # another workspace may not be migrated


def test_vault_note_owner_reads_v4_links() -> None:
    from core.vault_send import _plaud_url_id

    assert _plaud_url_id([f"https://web.plaud.ai/file/of_{LEGACY}"]) == LEGACY
    assert _plaud_url_id([f"https://web.plaud.ai/file/{LEGACY}"]) == LEGACY


# ---------- auth on a migrated account ----------


def test_login_check_accepts_a_migrated_account(tmp_path, monkeypatch) -> None:
    """The app's cURL import used to report "check your network" here."""
    import core.web_auth as web_auth_mod
    from core.web_auth import import_web_auth
    from tests.test_web_auth import _clear_auth_env

    _clear_auth_env(monkeypatch)

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/file/simple/web":
            return httpx.Response(200, request=request, json=MIGRATED)
        if request.url.path == "/file-app/v4/recordings/all":
            return httpx.Response(200, request=request, json=ok({"items": [], "next_cursor": ""}))
        raise AssertionError(request.url.path)

    def candidate_client(cfg, *, timeout, record_auth_rejections=True):
        client = PlaudClient(cfg, timeout=timeout, record_auth_rejections=record_auth_rejections)
        client._client.close()
        client._client = httpx.Client(base_url=cfg.base_url, transport=httpx.MockTransport(handler))
        return client

    monkeypatch.setattr(web_auth_mod, "PlaudClient", candidate_client)
    result = import_web_auth(
        {"authorization": "Bearer candidate.token.value", "x_device_id": "device"},
        env_path=tmp_path / ".env",
    )
    assert result.status == "ok"
    assert plaud_ids.read_api_version() == "v4"


def test_workspace_bootstrap_reads_plaud_web_4_session() -> None:
    from core.ws_refresh import parse_workspace_list

    tokens = {
        "epoch": "e",
        "byWsId": {
            "ws_a": {
                "token": "access",
                "tokenType": "Bearer",
                "expiresAt": 1797000000000,
                "refreshToken": "refresh-a",
                "refreshExpiresAt": 1799500000000,
            }
        },
    }
    workspace = {"list": [{"workspaceId": "ws_a", "domain": "https://api-apne1.plaud.ai"}], "currentId": "ws_a"}

    bare = parse_workspace_list(json.dumps(tokens))
    combined = parse_workspace_list(json.dumps({"tokens": tokens, "workspace": workspace}))

    assert [(e.workspace_id, e.refresh_token, e.refresh_expires_at) for e in bare] == [
        ("ws_a", "refresh-a", 1799500000)
    ]
    assert combined[0].domain == "https://api-apne1.plaud.ai"


def test_sync_refreshes_folder_membership_and_keeps_size(tmp_path) -> None:
    from core.models import PlaudFile
    from core.storage import Storage

    storage = Storage(tmp_path / "plaud.db")
    storage.upsert_files([PlaudFile(id="a", filename="A", filesize=123)], now=1)
    storage.set_file_folders("a", ["old"])
    storage.upsert_files([PlaudFile(id="b", filename="B")], now=1)
    storage.set_file_folders("b", ["keep"])
    with storage._connect() as conn:  # both local edits are older than the hold window
        conn.execute("UPDATE files SET folder_set_at = 0")

    storage.upsert_files(
        [PlaudFile(id="a", filename="A2", folder_id=FOLDER), PlaudFile(id="b", filename="B", folder_id=None)],
        now=2,
    )
    with storage._connect() as conn:
        rows = dict(conn.execute("SELECT file_id, folder_id FROM file_folders").fetchall())
        size = conn.execute("SELECT filesize FROM files WHERE id='a'").fetchone()[0]
    assert rows == {"a": FOLDER, "b": "keep"}  # None = listing silent -> untouched
    assert size == 123

    storage.upsert_files([PlaudFile(id="a", filename="A2", folder_id="")], now=3)
    with storage._connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM file_folders WHERE file_id='a'").fetchone()[0] == 0


def test_sync_does_not_undo_a_fresh_local_move(tmp_path) -> None:
    """The 4.0 listing trails a move; a local change outranks it for a while."""
    from core.models import PlaudFile
    from core.storage import Storage

    storage = Storage(tmp_path / "plaud.db")
    storage.upsert_files([PlaudFile(id="a", filename="A")], now=1)
    storage.set_file_folders("a", ["new"])  # the app just moved it

    storage.upsert_files([PlaudFile(id="a", filename="A", folder_id="old")], now=2)  # stale listing
    with storage._connect() as conn:
        assert conn.execute("SELECT folder_id FROM file_folders WHERE file_id='a'").fetchone()[0] == "new"
        conn.execute("UPDATE files SET folder_set_at = 0 WHERE id = 'a'")  # hold window over

    storage.upsert_files([PlaudFile(id="a", filename="A", folder_id="old")], now=3)
    with storage._connect() as conn:
        assert conn.execute("SELECT folder_id FROM file_folders WHERE file_id='a'").fetchone()[0] == "old"
        assert conn.execute("SELECT folder_set_at FROM files WHERE id='a'").fetchone()[0] is None
