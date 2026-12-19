"""Speaker real-name proposal for the dual-transcribe pipeline.

Cross-references three sources (PLAN-v0.7 §3):
  1. ElevenLabs (CMDS) segments — utterance content per speaker_n
  2. Plaud transcript — its own speaker labels (may already carry real names)
  3. The vault's Transcription Context note — real-name roster + common
     STT-misrecognition corrections ("오류: 홍길둥" → 홍길동)

plus the saved-speakers roster accumulated from previously confirmed maps.
Returns `[{speaker, name, confidence, evidence}]` for the confirmation UI.
"""

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any

from . import app_config
from .storage import Storage

CONTEXT_RELPATH = "50. Assets/53. Transcription Context/transcription-context-compact.md"
MAX_CONTEXT_CHARS = 6000
SAMPLE_PER_SPEAKER = 6
MAX_SAMPLE_CHARS = 9000


def transcription_context_path() -> Path | None:
    """The roster note — `transcription_context_path` in config, else the vault default."""
    from .glossary import context_path

    path = context_path()
    return path if path is not None and path.exists() else None


def load_transcription_context(*, hint: str = "", max_chars: int = MAX_CONTEXT_CHARS) -> str:
    """Roster blocks plus the glossary note, for the final-transcript and
    speaker-name prompts.

    Glossary first: it is the note the user keeps current by hand, and it is
    short. The roster follows within `max_chars`.
    """
    from .glossary import load_for_prompt

    glossary = load_for_prompt()
    roster = _roster_sections(hint=hint, max_chars=max_chars)
    if glossary and roster:
        return f"### 용어집\n{glossary}\n\n### 실명 로스터\n{roster}"
    return glossary or roster


def _roster_sections(*, hint: str = "", max_chars: int = MAX_CONTEXT_CHARS) -> str:
    """Roster blocks from the vault context note, most relevant first.

    The note is organized as `## section` headings with ~190-token code
    blocks. Section 1 (핵심 인물) is always included; other sections are
    ranked by keyword overlap with `hint` (title/folder/tags) so e.g. an LG
    recording pulls the LG contacts block.
    """
    path = transcription_context_path()
    if path is None:
        return ""
    try:
        raw = path.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return ""

    sections = re.split(r"\n(?=## )", raw)
    if not sections:
        return ""
    head, rest = [], []
    hint_words = {w for w in re.split(r"[\s·/,()]+", hint.lower()) if len(w) >= 2}
    for sec in sections:
        if not sec.strip().startswith("## "):
            continue
        first = sec.strip().splitlines()[0]
        if "1." in first or "핵심" in first:
            head.append(sec)
            continue
        score = sum(1 for w in hint_words if w in sec.lower())
        rest.append((score, sec))
    rest.sort(key=lambda t: t[0], reverse=True)
    ordered = head + [sec for score, sec in rest if score > 0]
    # With no hint matches, still include the next block or two as general roster.
    if len(ordered) == len(head):
        ordered += [sec for _, sec in rest[:2]]
    out = "\n".join(ordered)
    return out[:max_chars]


def _cmds_sample(storage: Storage, file_id: str) -> str:
    row = storage.get_cmds_transcript(file_id)
    if not row:
        return ""
    segs = json.loads(row["segments"] or "[]")
    per_speaker: dict[str, list[str]] = {}
    for s in segs:
        sp = s.get("speaker") or "?"
        bucket = per_speaker.setdefault(sp, [])
        if len(bucket) >= SAMPLE_PER_SPEAKER:
            continue
        secs = int(s.get("start_ms") or 0) // 1000
        bucket.append(f"[{secs // 60}:{secs % 60:02d}] {sp}: {(s.get('content') or '').strip()}")
    lines: list[str] = []
    for sp in sorted(per_speaker):
        lines.extend(per_speaker[sp])
        lines.append("")
    return "\n".join(lines)[:MAX_SAMPLE_CHARS]


def _plaud_sample(storage: Storage, file_id: str) -> str:
    row = storage.get_content_row(file_id)
    if not row:
        return ""
    segs = json.loads(row["transcript"] or "[]")
    lines = []
    for s in segs[:80]:
        secs = int(s.get("start_time") or 0) // 1000
        speaker = s.get("speaker") or s.get("original_speaker") or "?"
        lines.append(
            f"[{secs // 60}:{secs % 60:02d}] {speaker}: {(s.get('content') or '').strip()}"
        )
    return "\n".join(lines)[:MAX_SAMPLE_CHARS]


def _hint(storage: Storage, file_id: str) -> str:
    parts = []
    file_row = storage.get_file_row(file_id)
    if file_row:
        parts.append(file_row["filename"] or "")
    meta = storage.get_note_metadata(file_id)
    if meta:
        parts.append(meta["folder_name"] or "")
        parts.append(meta["category"] or "")
    parts.extend(r["tag"] for r in storage.list_note_tags(file_id))
    return " ".join(filter(None, parts))


def plaud_name_matches(
    storage: Storage, file_id: str, *, min_share: float = 0.34
) -> tuple[list[tuple[str, int]], list[dict[str, Any]]]:
    """Who Plaud says is talking, lined up against the CMDS speaker numbers.

    Returns ``(named, matches)``: the real names on the Plaud transcript with
    their line counts — names the user set there, or Plaud's voice ID — and,
    for each CMDS speaker, the Plaud name sharing the most of its speaking
    time. A match below `min_share` keeps its best guess but is marked weak.
    Mirrors the app's `SpeakerSamples.plaudMatches`.
    """
    from .relabel import is_placeholder

    content = storage.get_content_row(file_id)
    plaud = json.loads(content["transcript"] or "[]") if content else []
    named_counts: dict[str, int] = {}
    reference: list[tuple[str, int, int]] = []
    for seg in plaud:
        name = (seg.get("speaker") or seg.get("original_speaker") or "").strip()
        if not name or is_placeholder(name):
            continue
        named_counts[name] = named_counts.get(name, 0) + 1
        start = int(seg.get("start_time") or 0)
        reference.append((name, start, max(start, int(seg.get("end_time") or start))))
    named = sorted(named_counts.items(), key=lambda kv: kv[1], reverse=True)

    row = storage.get_cmds_transcript(file_id)
    segs = json.loads(row["segments"] or "[]") if row else []
    overlap: dict[str, dict[str, int]] = {}
    total: dict[str, int] = {}
    reference.sort(key=lambda r: r[1])
    for seg in segs:
        speaker = (seg.get("speaker") or "").strip()
        start = int(seg.get("start_ms") or 0)
        end = max(start, int(seg.get("end_ms") or start))
        if not speaker or end <= start:
            continue
        total[speaker] = total.get(speaker, 0) + end - start
        for name, r_start, r_end in reference:
            if r_start >= end:
                break
            shared = min(end, r_end) - max(start, r_start)
            if shared > 0:
                bucket = overlap.setdefault(speaker, {})
                bucket[name] = bucket.get(name, 0) + shared

    matches = []
    for speaker in sorted(total):
        by_name = overlap.get(speaker) or {}
        if not by_name:
            continue
        name, shared = max(by_name.items(), key=lambda kv: kv[1])
        if name == speaker:
            continue
        share = shared / total[speaker]
        matches.append(
            {
                "speaker": speaker,
                "name": name,
                "share": round(share, 2),
                "strong": share >= min_share,
            }
        )
    return named, matches


def speaker_hints_text(storage: Storage, file_id: str) -> str:
    """The speaker clues for the final-transcript prompt, as plain lines."""
    named, matches = plaud_name_matches(storage, file_id)
    if not named:
        return "(없음 — Plaud 전사의 화자도 번호뿐)"
    lines = [
        "Plaud 전사에 이름이 붙은 화자 (사용자가 Plaud에서 지정한 실명 — 사람 자체는 신뢰, "
        "줄 단위 구분은 부정확할 수 있음): "
        + ", ".join(f"{name}({count}줄)" for name, count in named)
    ]
    if matches:
        lines.append("CMDS 화자 ↔ Plaud 이름 (같은 시간대에 말한 비율):")
        for m in matches:
            weak = "" if m["strong"] else " — 약함, 발화 내용으로 확인"
            lines.append(f"- {m['speaker']} → {m['name']} ({round(m['share'] * 100)}%{weak})")
    return "\n".join(lines)


def parse_proposal(raw: str) -> list[dict[str, Any]]:
    """Extract the JSON array from model output (fences/prose tolerated)."""
    match = re.search(r"\[.*\]", raw, re.DOTALL)
    if not match:
        return []
    try:
        data = json.loads(match.group(0))
    except json.JSONDecodeError:
        return []
    out = []
    for item in data:
        if not isinstance(item, dict) or not item.get("speaker"):
            continue
        out.append(
            {
                "speaker": str(item["speaker"]),
                "name": str(item.get("name") or "").strip(),
                "confidence": float(item.get("confidence") or 0),
                "evidence": str(item.get("evidence") or "").strip(),
            }
        )
    return out


class SpeakerProposalUnavailable(RuntimeError):
    """No proposal could be produced, for a reason the UI should show.

    Distinct from "there is nothing to propose": a recording with no CMDS
    transcript yet legitimately has no speakers, and that returns an empty
    list instead of raising.
    """


def speaker_skeleton(storage: Storage, file_id: str) -> list[dict[str, Any]]:
    """One blank entry per real CMDS speaker, in transcript order.

    The confirmation sheet still needs the speaker list even when the model
    could not suggest names — the user types them in, helped by the per-speaker
    transcript samples.
    """
    from .dual_pipeline import cmds_speakers

    return [
        {"speaker": sp, "name": "", "confidence": 0.0, "evidence": ""}
        for sp in cmds_speakers(storage, file_id)
    ]


def proposal_is_empty(proposal: list[dict[str, Any]]) -> bool:
    """True when a stored proposal carries no usable suggestion.

    A failed run persists one blank entry per speaker, which is truthy — so
    callers that only test `not proposal` treat it as a real answer and never
    retry. Check this instead.
    """
    return not any((p.get("name") or "").strip() for p in proposal)


def propose_speaker_names(
    storage: Storage, file_id: str, *, model: str = ""
) -> list[dict[str, Any]]:
    """LLM proposal, aligned to the actual CMDS speaker set."""
    from .dual_pipeline import cmds_speakers
    from .summarize import model_available, run_model
    from .templates import load_template

    speakers = cmds_speakers(storage, file_id)
    if not speakers:
        return []
    model = model or app_config.metadata_model()
    if not model_available(model):
        raise SpeakerProposalUnavailable(f"model '{model}' unavailable (CLI missing or no API key)")

    file_row = storage.get_file_row(file_id)
    known = ", ".join(r["name"] for r in storage.list_speakers()) or "(없음)"
    prompt = load_template("speaker-names").render(
        title=(file_row["filename"] if file_row else "") or "",
        transcription_context=load_transcription_context(hint=_hint(storage, file_id)) or "(없음)",
        known_speakers=known,
        cmds_sample=_cmds_sample(storage, file_id),
        plaud_sample=_plaud_sample(storage, file_id) or "(없음)",
    )
    from .summarize import ModelFailed, ModelNotInstalled

    try:
        raw = run_model(model, prompt, model_id=app_config.model_id_for(model) or None)
    except (ModelFailed, ModelNotInstalled) as exc:
        # An exhausted subscription quota and a revoked token both land here.
        raise SpeakerProposalUnavailable(str(exc)) from exc
    proposal = parse_proposal(raw)
    if not proposal:
        raise SpeakerProposalUnavailable("model reply contained no usable speaker JSON")

    # Align to the real speaker set: keep order, fill gaps, drop unknowns.
    by_speaker = {p["speaker"]: p for p in proposal}
    return [
        by_speaker.get(sp, {"speaker": sp, "name": "", "confidence": 0.0, "evidence": ""})
        for sp in speakers
    ]
