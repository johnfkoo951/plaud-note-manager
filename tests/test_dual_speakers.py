from __future__ import annotations

import json
import time
from pathlib import Path

import pytest

from core import dual_speakers as ds
from core.models import FileContent, PlaudFile, TranscriptSegment
from core.storage import Storage

NOW = int(time.time())

CONTEXT_MD = """---
date created: 2026-03-29
---
# Transcription Context (Compact)

## 1. 핵심 인물 (CMDSPACE)

```
구요한 — 커맨드스페이스 대표
홍길동 — 교사 (오류: 홍길둥)
```

## 2. LG 교육 담당자

```
이경채 — LG 인화원
```

## 3. 재즈 뮤지션

```
KoN — 바이올린
```
"""


@pytest.fixture()
def vault(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    ctx = tmp_path / ds.CONTEXT_RELPATH
    ctx.parent.mkdir(parents=True)
    ctx.write_text(CONTEXT_MD, encoding="utf-8")
    from core import app_config

    monkeypatch.setattr(app_config, "obsidian_vault", lambda: tmp_path)
    return tmp_path


def test_context_always_includes_roster_and_ranks_by_hint(vault: Path) -> None:
    out = ds.load_transcription_context(hint="LG 인화원 임원교육")
    assert "구요한" in out  # §1 always in
    assert "이경채" in out  # hint-matched block
    assert "KoN" not in out  # unmatched block dropped when hints match


def test_context_without_hint_still_carries_some_blocks(vault: Path) -> None:
    out = ds.load_transcription_context(hint="")
    assert "구요한" in out
    # general fallback keeps a couple of extra blocks
    assert "이경채" in out


def test_context_missing_vault(monkeypatch: pytest.MonkeyPatch) -> None:
    from core import app_config

    monkeypatch.setattr(app_config, "obsidian_vault", lambda: None)
    assert ds.load_transcription_context() == ""


def test_parse_proposal_tolerates_fences_and_junk() -> None:
    raw = 'Here you go:\n```json\n[{"speaker":"speaker_0","name":"구요한","confidence":0.9,"evidence":"[0:12] 자기소개"}]\n```'
    parsed = ds.parse_proposal(raw)
    assert parsed == [
        {"speaker": "speaker_0", "name": "구요한", "confidence": 0.9, "evidence": "[0:12] 자기소개"}
    ]
    assert ds.parse_proposal("no json here") == []


def test_propose_aligns_to_actual_speaker_set(
    tmp_path: Path, vault: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    storage = Storage(tmp_path / "plaud.db")
    storage.upsert_file(PlaudFile(id="f1", filename="LG 회의"), now=NOW)
    storage.save_content(
        FileContent(
            file_id="f1",
            title="LG 회의",
            transcript=[
                TranscriptSegment(
                    start_time=0, end_time=900, speaker="구요한", content="안녕하세요"
                )
            ],
        ),
        now=NOW,
    )
    storage.save_cmds_transcript(
        file_id="f1",
        model="scribe_v1",
        language="ko",
        text="…",
        segments_json=json.dumps(
            [
                {"start_ms": 0, "speaker": "speaker_0", "content": "안녕하세요 구요한입니다"},
                {"start_ms": 1000, "speaker": "speaker_1", "content": "네"},
            ]
        ),
        now=NOW,
    )

    from core import summarize

    monkeypatch.setattr(summarize, "model_available", lambda m: True)
    # Model answers only speaker_0 and hallucinates speaker_9.
    monkeypatch.setattr(
        summarize,
        "run_model",
        lambda m, prompt, model_id=None, **kw: json.dumps(
            [
                {
                    "speaker": "speaker_0",
                    "name": "구요한",
                    "confidence": 0.9,
                    "evidence": "자기소개",
                },
                {"speaker": "speaker_9", "name": "유령", "confidence": 0.9, "evidence": ""},
            ]
        ),
    )
    proposal = ds.propose_speaker_names(storage, "f1", model="codex")
    assert [p["speaker"] for p in proposal] == ["speaker_0", "speaker_1"]
    assert proposal[0]["name"] == "구요한"
    assert proposal[1]["name"] == ""  # gap filled, ghost dropped


# ----- failure handling -------------------------------------------------


def _seed_two_speakers(tmp_path: Path) -> Storage:
    storage = Storage(tmp_path / "plaud.db")
    storage.upsert_file(PlaudFile(id="f1", filename="세미나"), now=NOW)
    storage.save_cmds_transcript(
        file_id="f1",
        model="scribe_v1",
        language="ko",
        text="…",
        segments_json=json.dumps(
            [
                {"start_ms": 0, "speaker": "speaker_0", "content": "안녕하세요"},
                {"start_ms": 1000, "speaker": "speaker_1", "content": "네 반갑습니다"},
            ]
        ),
        now=NOW,
    )
    return storage


def test_proposal_is_empty_distinguishes_a_failed_run_from_a_real_answer() -> None:
    blank = [
        {"speaker": "speaker_0", "name": "", "confidence": 0.0, "evidence": ""},
        {"speaker": "speaker_1", "name": "", "confidence": 0.0, "evidence": ""},
    ]
    # The blank skeleton is truthy, which is exactly why `not proposal` was
    # never enough to trigger a retry.
    assert blank
    assert ds.proposal_is_empty(blank) is True
    assert ds.proposal_is_empty([{**blank[0], "name": "구요한"}, blank[1]]) is False
    assert ds.proposal_is_empty([]) is True


def test_speaker_skeleton_lists_every_real_speaker(tmp_path: Path) -> None:
    storage = _seed_two_speakers(tmp_path)
    skeleton = ds.speaker_skeleton(storage, "f1")
    assert [p["speaker"] for p in skeleton] == ["speaker_0", "speaker_1"]
    assert all(p["name"] == "" for p in skeleton)


def test_unavailable_model_raises_instead_of_persisting_a_blank_answer(
    tmp_path: Path, vault: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    storage = _seed_two_speakers(tmp_path)
    from core import summarize

    monkeypatch.setattr(summarize, "model_available", lambda m: False)
    with pytest.raises(ds.SpeakerProposalUnavailable):
        ds.propose_speaker_names(storage, "f1", model="codex")


def test_model_failure_is_reported_as_unavailable(
    tmp_path: Path, vault: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    storage = _seed_two_speakers(tmp_path)
    from core import summarize

    monkeypatch.setattr(summarize, "model_available", lambda m: True)

    def out_of_quota(*a, **k):
        raise summarize.ModelFailed("codex CLI failed (exit 1): You've hit your usage limit.")

    monkeypatch.setattr(summarize, "run_model", out_of_quota)
    with pytest.raises(ds.SpeakerProposalUnavailable, match="usage limit"):
        ds.propose_speaker_names(storage, "f1", model="codex")


def test_unparseable_reply_raises_rather_than_returning_blanks(
    tmp_path: Path, vault: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    storage = _seed_two_speakers(tmp_path)
    from core import summarize

    monkeypatch.setattr(summarize, "model_available", lambda m: True)
    monkeypatch.setattr(summarize, "run_model", lambda *a, **k: "I cannot determine the speakers.")
    with pytest.raises(ds.SpeakerProposalUnavailable):
        ds.propose_speaker_names(storage, "f1", model="codex")


def test_recording_without_a_cmds_transcript_has_nothing_to_propose(tmp_path: Path) -> None:
    storage = Storage(tmp_path / "plaud.db")
    storage.upsert_file(PlaudFile(id="empty", filename="x"), now=NOW)
    # No speakers is not a failure — it returns empty rather than raising.
    assert ds.propose_speaker_names(storage, "empty", model="codex") == []


# -- Plaud names as speaker clues -------------------------------------------


def _hint_storage(
    tmp_path: Path, plaud: list[tuple[str, int, int]], cmds: list[tuple[str, int, int]]
) -> Storage:
    s = Storage(tmp_path / "hints.db")
    s.upsert_file(PlaudFile(id="h1", filename="성경공부"), now=NOW)
    s.save_content(
        FileContent(
            file_id="h1",
            title="성경공부",
            transcript=[
                TranscriptSegment(start_time=a, end_time=b, speaker=name, content="…")
                for name, a, b in plaud
            ],
        ),
        now=NOW,
    )
    if cmds:
        s.save_cmds_transcript(
            file_id="h1",
            model="scribe_v1",
            language="ko",
            text="…",
            segments_json=json.dumps(
                [{"speaker": sp, "start_ms": a, "end_ms": b, "content": "…"} for sp, a, b in cmds]
            ),
            now=NOW,
        )
    return s


def test_plaud_names_line_up_with_cmds_numbers(tmp_path: Path) -> None:
    s = _hint_storage(
        tmp_path,
        plaud=[("홍길동", 0, 9000), ("김철수", 9000, 12000), ("Speaker 3", 12000, 20000)],
        cmds=[("speaker_0", 0, 9000), ("speaker_1", 9000, 12000), ("speaker_2", 12000, 20000)],
    )
    named, matches = ds.plaud_name_matches(s, "h1")
    assert named == [("홍길동", 1), ("김철수", 1)]  # Plaud's own numbers are not names
    assert [(m["speaker"], m["name"], m["strong"]) for m in matches] == [
        ("speaker_0", "홍길동", True),
        ("speaker_1", "김철수", True),
    ]
    text = ds.speaker_hints_text(s, "h1")
    assert "홍길동(1줄), 김철수(1줄)" in text
    assert "- speaker_0 → 홍길동 (100%)" in text


def test_a_weak_match_is_marked_for_checking(tmp_path: Path) -> None:
    s = _hint_storage(
        tmp_path,
        plaud=[("홍길동", 0, 2000)],
        cmds=[("speaker_0", 0, 10000)],
    )
    _, matches = ds.plaud_name_matches(s, "h1")
    assert matches[0]["strong"] is False
    assert "약함" in ds.speaker_hints_text(s, "h1")


def test_no_named_plaud_speakers_says_so(tmp_path: Path) -> None:
    s = _hint_storage(tmp_path, plaud=[("Speaker 1", 0, 1000)], cmds=[])
    assert ds.speaker_hints_text(s, "h1").startswith("(없음")
