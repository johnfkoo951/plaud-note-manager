"""Integrated summary: fuse CMDS (ElevenLabs) + Plaud transcripts and summaries.

CMDS gives accurate diarization but may miss/garble words.
Plaud gives better word coverage but worse speaker attribution.
The model is asked to produce BOTH a final transcript AND a summary. The
current template uses explicit BEGIN/END markers; the older default template
uses a single ``===TRANSCRIPT===`` separator. Both formats are supported so
existing slots keep working while the integrated template remains stricter.
"""

from __future__ import annotations

import json
import re
import time
from pathlib import Path
from typing import Any

from .paths import integrated_error_path, integrated_paths
from .summarize import failure_reason, run_model
from .templates import KIND_INTEGRATED, load_template, require_kind

_FT_RE = re.compile(
    r"===FINAL_TRANSCRIPT_BEGIN===\s*(.*?)\s*===FINAL_TRANSCRIPT_END===",
    re.DOTALL,
)
_SUM_RE = re.compile(
    r"===SUMMARY_BEGIN===\s*(.*?)\s*===SUMMARY_END===",
    re.DOTALL,
)
_REVIEW_RE = re.compile(
    r"===REVIEW_BEGIN===\s*(.*?)\s*===REVIEW_END===",
    re.DOTALL,
)

# Written in place of a section the reply did not have, so the slot still
# shows something. Readers that pass a transcript on treat it as absent.
NO_TRANSCRIPT = "(no transcript section)"
NO_SUMMARY = "(no summary section)"


def split_integrated(raw: str) -> tuple[str, str]:
    """Pull the transcript / summary parts out of the model's combined output.

    Returns ``(transcript, summary)``. If explicit integrated markers are
    missing, fall back to the legacy ``===TRANSCRIPT===`` separator, where the
    summary is above the marker and the transcript is below it. If neither
    format appears, keep the model output as summary text and leave transcript
    empty so callers can still show the raw result.
    """
    # The review block can sit anywhere — after the legacy marker it would
    # otherwise end up inside the transcript.
    raw = _REVIEW_RE.sub("", raw)
    ft = _FT_RE.search(raw)
    su = _SUM_RE.search(raw)
    if ft or su:
        transcript = ft.group(1).strip() if ft else ""
        summary = su.group(1).strip() if su else ""
        return transcript, summary

    if "===TRANSCRIPT===" in raw:
        summary, _, transcript = raw.partition("===TRANSCRIPT===")
        return transcript.strip(), summary.strip()

    return "", raw.strip()


def integrate_timeout(cmds_transcript: str, plaud_transcript: str) -> int:
    """Seconds to give the model for one integrate run.

    The reply rewrites the whole transcript, so its length — and the time it
    takes — grows with the recording. A flat 10 minutes cut off a two-hour
    Bible study (≈120k characters in) halfway. Ten minutes at least, one more
    second per 60 input characters, an hour at most.
    """
    chars = len(cmds_transcript) + len(plaud_transcript)
    return max(600, min(3600, 600 + chars // 60))


def split_review(raw: str) -> str:
    """The verification notes (names, content, logic), or "" when absent."""
    match = _REVIEW_RE.search(raw)
    return match.group(1).strip() if match else ""


def collect_inputs(storage: Any, file_id: str) -> dict[str, str]:
    """Assemble the CMDS/Plaud text inputs the integrated prompt needs.

    Mirrors what the `cmds-integrate` CLI builds; shared so the dual pipeline
    produces identical prompts.
    """
    import json

    cmds_text = ""
    speakers = ""
    cmds_row = storage.get_cmds_transcript(file_id)
    if cmds_row:
        segs = json.loads(cmds_row["segments"] or "[]")
        sp_set = sorted({s.get("speaker") for s in segs if s.get("speaker")})
        speakers = ", ".join(filter(None, sp_set))
        cmds_text = "\n".join(
            f"[{int(s.get('start_ms') or 0) / 1000:.1f}s] "
            f"{s.get('speaker') or ''}: {s.get('content') or ''}"
            for s in segs
        )

    plaud_text = ""
    plaud_summaries = ""
    title = ""
    keywords = ""
    content_row = storage.get_content_row(file_id)
    if content_row:
        title = content_row["title"] or ""
        keywords = ", ".join(json.loads(content_row["keywords"] or "[]")[:15])
        tr_segs = json.loads(content_row["transcript"] or "[]")
        plaud_text = "\n".join(
            f"[{int(s.get('start_time') or 0) / 1000:.1f}s] "
            f"{s.get('speaker') or ''}: {s.get('content') or ''}"
            for s in tr_segs
        )
        primary = content_row["summary_md"] or ""
        extras = json.loads(content_row["summary_extra"] or "[]")
        blocks = []
        if primary:
            blocks.append(f"### Primary\n\n{primary}")
        for i, body in enumerate(extras):
            blocks.append(f"### Template {i + 1}\n\n{body}")
        plaud_summaries = "\n\n".join(blocks) or "(없음)"

    from .dual_speakers import speaker_hints_text

    return {
        "cmds_transcript": cmds_text,
        "plaud_transcript": plaud_text,
        "plaud_summaries": plaud_summaries,
        "title": title,
        "keywords": keywords,
        "speakers": speakers,
        # Names the user gave speakers on Plaud, matched to CMDS numbers.
        "speaker_hints": speaker_hints_text(storage, file_id),
    }


def integrate(
    *,
    file_id: str,
    model: str,
    template_name: str,
    cmds_transcript: str,
    plaud_transcript: str,
    plaud_summaries: str,
    title: str = "",
    keywords: str = "",
    speakers: str = "",
    model_id: str = "",
    transcription_context: str = "",
    speaker_hints: str = "",
) -> dict[str, Path]:
    """Run the integrated prompt and persist all/transcript/summary outputs."""
    template = load_template(template_name)
    require_kind(template, KIND_INTEGRATED)  # before the model call and any write
    prompt = template.render(
        title=title,
        keywords=keywords,
        speakers=speakers,
        cmds_transcript=cmds_transcript,
        plaud_transcript=plaud_transcript,
        plaud_summaries=plaud_summaries,
        transcription_context=transcription_context or "(없음)",
        speaker_hints=speaker_hints or "(없음)",
    )
    output_model = model_id or model
    error_path = integrated_error_path(file_id, model=output_model, template=template_name)
    try:
        response = run_model(
            model,
            prompt,
            model_id=model_id or None,
            timeout=integrate_timeout(cmds_transcript, plaud_transcript),
        )
    except Exception as exc:
        # Kept beside the slot's outputs so the app can say why this slot
        # failed, even when Generate All ran several at once.
        record = {
            "at": int(time.time()),
            "provider": model,
            "model": output_model,
            "template": template_name,
            "reason": failure_reason(exc),
        }
        error_path.write_text(json.dumps(record, ensure_ascii=False), encoding="utf-8")
        raise
    transcript, summary = split_integrated(response)

    paths = integrated_paths(file_id, model=output_model, template=template_name)
    front = (
        f"---\nfile_id: {file_id}\nprovider: {model}\nmodel: {output_model}\n"
        f"template: {template_name}\nkind: integrated\n---\n\n"
    )
    paths["all"].write_text(front + response, encoding="utf-8")
    paths["transcript"].write_text(
        front.replace("kind: integrated", "kind: transcript") + (transcript or NO_TRANSCRIPT),
        encoding="utf-8",
    )
    paths["summary"].write_text(
        front.replace("kind: integrated", "kind: summary") + (summary or NO_SUMMARY),
        encoding="utf-8",
    )
    review = split_review(response)
    if review:
        paths["review"].write_text(
            front.replace("kind: integrated", "kind: review") + review, encoding="utf-8"
        )
    else:
        # A rerun without a review must not leave the previous one standing.
        paths["review"].unlink(missing_ok=True)
    error_path.unlink(missing_ok=True)
    return paths
