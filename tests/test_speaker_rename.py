"""Speaker renames mirror Plaud Web 4.0: transcript + polished copy + summary
text + the name list, never touching a longer label that merely starts the
same way."""

from __future__ import annotations

import json
from subprocess import run as run_local_python  # bound before the suite's CLI guard
from typing import Any

import httpx

from core.client import PlaudClient
from core.config import PlaudConfig
from core.speaker_rename import (
    clean_mapping,
    rename_all,
    rename_at,
    replace_name_in_markdown,
    replace_names_in_markdown,
    saved_names,
)


def _segs(*speakers: str) -> list[dict[str, Any]]:
    return [
        {"start_time": i * 1000, "speaker": s, "original_speaker": s, "content": "…"}
        for i, s in enumerate(speakers)
    ]


def test_rename_all_is_simultaneous_and_keeps_the_original() -> None:
    segs = _segs("화자1", "화자2", "화자1")
    out, changed = rename_all(segs, {"화자1": "화자2", "화자2": "화자1"})
    assert changed == 3
    assert [s["speaker"] for s in out] == ["화자2", "화자1", "화자2"]
    assert all(s["original_speaker"] == o["speaker"] for s, o in zip(out, segs))
    assert segs[0]["speaker"] == "화자1"  # input untouched


def test_rename_at_changes_only_that_segment_and_only_from_old() -> None:
    segs = _segs("화자1", "화자1")
    out, changed = rename_at(segs, 1000, "화자1", "구민서")
    assert changed == 1 and [s["speaker"] for s in out] == ["화자1", "구민서"]
    _out, none = rename_at(segs, 1000, "화자9", "구민서")
    assert none == 0


def test_summary_rewrite_is_whole_name_only() -> None:
    text = "화자1 발표 후 화자10이 질문했다. 화자1님 정리."
    assert replace_name_in_markdown(text, "화자1", "한서진") == (
        "한서진 발표 후 화자10이 질문했다. 한서진님 정리."
    )


def test_summary_rewrite_turns_speaker_chips_into_plain_names() -> None:
    text = 'Said by [<span class="speaker">화자2</span>] and 화자2.'
    assert replace_name_in_markdown(text, "화자2", "김도윤") == "Said by [김도윤] and 김도윤."


def test_summary_rewrite_leaves_text_already_using_the_longer_new_name() -> None:
    text = "Kim Lee spoke; then Kim."
    assert replace_name_in_markdown(text, "Kim", "Kim Lee") == "Kim Lee spoke; then Kim Lee."


def test_several_pairs_and_no_ops() -> None:
    assert clean_mapping({" 화자1 ": "한서진", "화자2": "화자2", "": "x", "화자3": " "}) == {
        "화자1": "한서진"
    }
    assert replace_names_in_markdown("화자1, 화자2", {"화자1": "A", "화자2": "B"}) == "A, B"


def test_saved_names_are_the_new_names_that_landed() -> None:
    before = _segs("화자1", "화자2")
    after, _ = rename_all(before, {"화자1": "한서진", "화자9": "없음"})
    assert saved_names(before, after, {"화자1": "한서진", "화자9": "없음"}) == ["한서진"]


# ------------------------------------------------------------ client (mocked)


def _client(handler) -> PlaudClient:
    config = PlaudConfig(
        authorization="bearer test",
        x_device_id="dev",
        x_pld_user="user",
        base_url="https://api-apne1.plaud.ai",
    )
    client = PlaudClient(config, api_version="v4")
    client._client = httpx.Client(base_url=config.base_url, transport=httpx.MockTransport(handler))
    return client


def test_v4_rename_writes_transcript_polished_summary_and_names() -> None:
    transcript = _segs("화자1", "화자2")
    objects = [
        {"object_type": t, "object_id": f"o_{t}", "content_id": f"c_{t}", "version_ms": 5}
        for t in ("TRANSCRIPT", "POLISHED_TRANSCRIPT", "SUMMARY")
    ]
    bodies = {
        "c_TRANSCRIPT": json.dumps(transcript),
        "c_POLISHED_TRANSCRIPT": json.dumps(transcript),
        "c_SUMMARY": "화자1과 화자2의 대화",
    }
    writes: list[dict[str, Any]] = []
    names: list[Any] = []

    def handler(request: httpx.Request) -> httpx.Response:
        path = request.url.path
        if path.startswith("/file-app/v4/files/detail/"):
            return httpx.Response(200, json={"status": 0, "data": {"objects": objects, "node": {}}})
        if path.startswith("/file-app/v4/files/contents/"):
            return httpx.Response(200, text=bodies[path.rsplit("/", 1)[-1]])
        if path.startswith("/file-app/v4/files/update/content/"):
            writes.append(json.loads(request.content))
            return httpx.Response(200, json={"status": 0, "data": {"version_ms": 6}})
        if path == "/file-app/v4/speaker/names":
            names.append(json.loads(request.content))
            return httpx.Response(200, json={"status": 0})
        return httpx.Response(404, json={"status": -1})

    with _client(handler) as client:
        result = client.rename_speakers("f_abc", {"화자1": "한서진"})

    assert result == {"transcript": 1, "polished": 1, "summary": True, "names": ["한서진"]}
    by_object = {w["object_id"]: w for w in writes}
    assert set(by_object) == {"o_TRANSCRIPT", "o_POLISHED_TRANSCRIPT", "o_SUMMARY"}
    assert all("has_replaced_speaker" not in w for w in writes)
    assert json.loads(by_object["o_TRANSCRIPT"]["content"])[0]["speaker"] == "한서진"
    assert by_object["o_SUMMARY"]["content"] == "한서진과 화자2의 대화"
    assert names[0]["names"][0]["name"] == "한서진"


# ------------------------------------------------------- trash and hotwords


def test_hotword_language_follows_the_script() -> None:
    from core.client_v4 import hotword_language

    assert hotword_language("한서진") == "ko"
    assert hotword_language("CMDS 지식관리") == "ko"
    assert hotword_language("カタカナ") == "ja"
    assert hotword_language("OpenRig") == "en"


def test_hotword_add_sends_language_and_omits_an_empty_misheard() -> None:
    sent: list[Any] = []

    def handler(request: httpx.Request) -> httpx.Response:
        sent.append(json.loads(request.content))
        return httpx.Response(200, json={"status": 0, "data": {"items": [{"duplicated": True}]}})

    with _client(handler) as client:
        result = client.add_hotwords(
            [
                {"word": "한서진", "replaced_word": ""},
                {"word": "OpenRig", "replaced_word": "오픈리그"},
            ]
        )

    assert sent[0]["items"] == [
        {"word": "한서진", "language": "ko"},
        {"word": "OpenRig", "language": "en", "replaced_word": "오픈리그"},
    ]
    assert result["requested"] == 2 and result["duplicated"] == 1


def test_trash_moves_the_recording_and_its_wrapper_with_a_fresh_version() -> None:
    calls: list[tuple[str, str, Any]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        path = request.url.path
        body = json.loads(request.content) if request.content else None
        calls.append((request.method, path, body))
        if path.startswith("/file-app/v4/files/detail/"):
            node = {"node_id": "n_rec", "parent_id": "n_wrap", "version_ms": 7}
            return httpx.Response(200, json={"status": 0, "data": {"node": node, "objects": []}})
        if path == "/file-app/v4/nodes/trash":
            return httpx.Response(200, json={"status": 0, "data": {"items": [], "failed": []}})
        return httpx.Response(404, json={"status": -1})

    with _client(handler) as client:
        client.trash_file("f_abc")

    method, _path, body = calls[-1]
    assert method == "DELETE"
    assert body == {
        "items": [{"node_id": "n_rec", "origin_version": 7}],
        "enable_move_parent_to_trash": True,
    }


def test_restore_uses_the_node_shown_in_the_trash() -> None:
    posted: list[Any] = []

    def handler(request: httpx.Request) -> httpx.Response:
        path = request.url.path
        if path == "/file-app/v4/folders/content":
            items = [{"node_id": "n_wrap", "file_id": "f_abc", "version_ms": 3}]
            return httpx.Response(200, json={"status": 0, "data": {"items": items}})
        if path == "/file-app/v4/nodes/restore":
            posted.append(json.loads(request.content))
            return httpx.Response(200, json={"status": 0, "data": {"items": [], "failed": []}})
        return httpx.Response(404, json={"status": -1})

    with _client(handler) as client:
        client.restore_file("f_abc")

    assert posted == [{"items": [{"node_id": "n_wrap", "origin_version": 3}]}]


def test_v4_only_features_say_so_on_a_3x_account() -> None:
    import pytest

    from core.client import PlaudAPIError

    with _client(lambda r: httpx.Response(404)) as client:
        client._api_version = "v3"
        with pytest.raises(PlaudAPIError, match="Plaud 4.0"):
            client.hotwords()


# ------------------------------------------------- decomposed Hangul (NFD)


def test_decomposed_labels_and_keys_match_either_way() -> None:
    import unicodedata

    nfd = unicodedata.normalize("NFD", "화자1")
    assert len(nfd) == 5  # what macOS Process handed the CLI
    stored_nfc = _segs("화자1", "화자2")
    out, changed = rename_all(stored_nfc, clean_mapping({nfd: "한서진"}))
    assert changed == 1 and out[0]["speaker"] == "한서진"

    stored_nfd = _segs(nfd, "화자2")  # written decomposed by an older app run
    out, changed = rename_all(stored_nfd, clean_mapping({"화자1": "한서진"}))
    assert changed == 1
    _out, one = rename_at(stored_nfd, 0, "화자1", "김도윤")
    assert one == 1


def test_cli_normalizes_its_arguments_before_parsing() -> None:
    import sys
    import unicodedata

    nfd = unicodedata.normalize("NFD", "한서진")
    code = "import sys; import cli.main; print(sys.argv[1] == {!r})".format(
        unicodedata.normalize("NFC", "한서진")
    )
    done = run_local_python(
        [sys.executable, "-c", code, nfd], capture_output=True, text=True, check=True
    )
    assert done.stdout.strip() == "True"
