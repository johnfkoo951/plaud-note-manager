"""Speaker renames the way Plaud Web 4.0 does them (bundle read 2026-12-20).

The web's "name this speaker" box changes three things and reports one:

- the transcript and its polished copy: every segment whose `speaker` is the
  old name gets the new one (or only the segment at one start time). The
  segment keeps `original_speaker`, so Plaud can still undo it;
- the summary markdown: the old name becomes the new one, but only as a whole
  name — "화자1" never touches "화자10";
- the workspace's name list (`/file-app/v4/speaker/names`): the new names,
  so they come back as suggestions next time.

Pure functions only; `client_v4` does the reads and writes.
"""

from __future__ import annotations

import re
from collections.abc import Iterable, Mapping
from typing import Any

from .relabel import nfc

# Plaud Web treats ASCII word characters as name boundaries (Korean names sit
# next to particles such as 님/이/가, which must not block a match).
_WORD = "A-Za-z0-9_"


def clean_mapping(mapping: Mapping[str, str]) -> dict[str, str]:
    """Drop empty names and no-op pairs; trim both sides."""
    cleaned: dict[str, str] = {}
    for old, new in mapping.items():
        old, new = nfc(old).strip(), nfc(new).strip()
        if old and new and old != new:
            cleaned[old] = new
    return cleaned


def rename_all(
    segments: list[dict[str, Any]], mapping: Mapping[str, str]
) -> tuple[list[dict[str, Any]], int]:
    """Every segment of each old speaker gets the new name, all at once (so a
    swap A→B, B→A works). Returns (segments, changed count)."""
    changed = 0
    out: list[dict[str, Any]] = []
    for seg in segments:
        old = seg.get("speaker")
        # NFC: labels written decomposed by older app runs still match.
        new = mapping.get(nfc(old)) if isinstance(old, str) else None
        if new and new != old:
            seg = {**seg, "speaker": new}
            seg.setdefault("original_speaker", old)
            changed += 1
        out.append(seg)
    return out, changed


def rename_at(
    segments: list[dict[str, Any]], start_time: int, old: str, new: str
) -> tuple[list[dict[str, Any]], int]:
    """Only the segment starting at `start_time`, and only while it is `old`."""
    changed = 0
    out: list[dict[str, Any]] = []
    for seg in segments:
        same = nfc(seg.get("speaker") or "") == nfc(old)
        if seg.get("start_time") == start_time and same and nfc(old) != nfc(new):
            seg = {**seg, "speaker": new}
            seg.setdefault("original_speaker", old)
            changed += 1
        out.append(seg)
    return out, changed


def replace_name_in_markdown(markdown: str, old: str, new: str) -> str:
    """Plaud Web's summary rewrite for one rename.

    A speaker chip `[<span …>old</span>]` becomes `[new]`; elsewhere `old`
    becomes `new` only as a whole name. `new` joins the alternation so text
    that already says `new` (which may contain `old`) is left alone.
    """
    if not markdown or not old or old == new:
        return markdown
    chip = re.compile(rf"\[<span[^>]*>{re.escape(old)}</span>\]")
    text = chip.sub(lambda _m: f"[{new}]", markdown)
    names = sorted({old, new} - {""}, key=len, reverse=True)
    pattern = re.compile(rf"(?<![{_WORD}])(?:{'|'.join(re.escape(n) for n in names)})(?![{_WORD}])")
    return pattern.sub(lambda m: new if m.group(0) == old else m.group(0), text)


def replace_names_in_markdown(markdown: str, mapping: Mapping[str, str]) -> str:
    for old, new in mapping.items():
        markdown = replace_name_in_markdown(markdown, old, new)
    return markdown


def saved_names(
    before: Iterable[dict[str, Any]], after: Iterable[dict[str, Any]], pairs: Mapping[str, str]
) -> list[str]:
    """New names that actually landed: the old name was there and the new one
    is there now. These go to the workspace's name list."""
    had = {nfc(seg.get("speaker") or "") for seg in before}
    has = {nfc(seg.get("speaker") or "") for seg in after}
    names = [new for old, new in pairs.items() if old != new and old in had and new in has]
    return list(dict.fromkeys(names))
