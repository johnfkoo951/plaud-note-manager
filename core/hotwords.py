"""Compare the CMDS glossary with Plaud 4.0 Hotwords — read-only preview.

Plaud 4.0 keeps a per-workspace transcription vocabulary ("Hotwords",
`/file-app/v4/hotwords/*`). An item is ``{word, replaced_word, language}``:
``word`` is the spelling Plaud should produce, ``replaced_word`` the text it
wrongly produces instead (empty for a plain vocabulary boost). That is the
same shape as a glossary line's ``표기`` and ``오류`` fields.

This module never writes — not to Plaud, not to the vault. It answers one
question: which glossary spellings are missing from Plaud, which match, and
which Plaud hotwords the glossary does not know yet.
"""

from __future__ import annotations

import re
import unicodedata
from dataclasses import dataclass, field
from typing import Any

from .glossary import AUTO_MARKER, strip_frontmatter

HOTWORDS_LIST_PATH = "/file-app/v4/hotwords/list"

# `- **표기** — 종류 · 호칭: a, b · 설명 · 오류: x, y`
_ENTRY_RE = re.compile(r"^-\s+\*\*(?P<term>[^*]+)\*\*\s*—\s*(?P<rest>.*)$")


@dataclass(frozen=True)
class GlossaryEntry:
    term: str
    kind: str = ""
    aliases: tuple[str, ...] = ()
    errors: tuple[str, ...] = ()
    section: str = ""
    # Only for local retrieval; never export to Plaud Hotwords.
    search_aliases: tuple[str, ...] = ()


@dataclass(frozen=True)
class HotwordCandidate:
    """One hotword the glossary would like Plaud to have."""

    word: str
    replaced_word: str = ""
    source_term: str = ""


@dataclass
class HotwordDiff:
    to_add: list[HotwordCandidate] = field(default_factory=list)
    matched: list[HotwordCandidate] = field(default_factory=list)
    plaud_only: list[dict[str, Any]] = field(default_factory=list)
    skipped: list[str] = field(default_factory=list)

    def as_dict(self) -> dict[str, Any]:
        def cand(c: HotwordCandidate) -> dict[str, str]:
            return {"word": c.word, "replaced_word": c.replaced_word, "term": c.source_term}

        return {
            "to_add": [cand(c) for c in self.to_add],
            "matched": [cand(c) for c in self.matched],
            "plaud_only": self.plaud_only,
            "skipped": self.skipped,
        }


def normalize(text: str) -> str:
    """Compare spellings the way a person would: NFC, case- and space-blind."""
    return re.sub(r"\s+", " ", unicodedata.normalize("NFC", text or "")).strip().casefold()


def _split_list(value: str) -> tuple[str, ...]:
    return tuple(part.strip() for part in value.split(",") if part.strip())


def parse_confirmed_entries(text: str) -> list[GlossaryEntry]:
    """Entries a person has confirmed — everything above the review queue.

    Lines under 「검토 대기」 (after AUTO_MARKER) were proposed by the model and
    are not trusted yet, so they never become hotword candidates.
    """
    body = strip_frontmatter(text)
    if AUTO_MARKER in body:
        body = body[: body.index(AUTO_MARKER)]
    entries: list[GlossaryEntry] = []
    section = ""
    for line in body.splitlines():
        if line.startswith("## "):
            section = line[3:].strip()
            continue
        match = _ENTRY_RE.match(line.strip())
        if not match:
            continue
        fields = [part.strip() for part in match.group("rest").split("·")]
        kind = fields[0] if fields else ""
        aliases: tuple[str, ...] = ()
        errors: tuple[str, ...] = ()
        search_aliases: tuple[str, ...] = ()
        for part in fields[1:]:
            if part.startswith("호칭:"):
                aliases = _split_list(part[len("호칭:") :])
            elif part.startswith(("동의어:", "별칭:")):
                search_aliases += _split_list(part.partition(":")[2])
            elif part.startswith("오류:"):
                errors = _split_list(part[len("오류:") :])
        entries.append(
            GlossaryEntry(
                term=match.group("term").strip(),
                kind=kind,
                aliases=aliases,
                errors=errors,
                section=section,
                search_aliases=search_aliases,
            )
        )
    return entries


def hotword_candidates(entry: GlossaryEntry) -> list[HotwordCandidate]:
    """Which spellings from one glossary line should Plaud's vocabulary hold.

    - the canonical spelling, as a plain hotword;
    - each 오류 as a correction pair (Plaud rewrites the misheard spelling to
      the canonical one in its own transcripts) — this is what a confirmed
      error line is for;
    - each 호칭 of two characters or more as a plain hotword, so a name said
      the short way is heard too. One-syllable call names are left out: they
      would bias ordinary words.

    Every kind (인물, 장소·기관, 용어) contributes; the review queue never does
    (see parse_confirmed_entries). Decided 2026-12-20.
    """
    term = entry.term.strip()
    candidates = [HotwordCandidate(word=term, source_term=term)]
    for error in entry.errors:
        if normalize(error) and normalize(error) != normalize(term):
            candidates.append(HotwordCandidate(word=term, replaced_word=error, source_term=term))
    for alias in entry.aliases:
        if len(alias.strip()) >= 2 and normalize(alias) != normalize(term):
            candidates.append(HotwordCandidate(word=alias.strip(), source_term=term))
    return candidates


def _plaud_key(item: dict[str, Any]) -> tuple[str, str]:
    return normalize(str(item.get("word") or "")), normalize(str(item.get("replaced_word") or ""))


def diff(entries: list[GlossaryEntry], plaud_items: list[dict[str, Any]]) -> HotwordDiff:
    """Classify every candidate against what Plaud already holds."""
    result = HotwordDiff()
    plaud_keys = {_plaud_key(item): item for item in plaud_items}
    plaud_words = {key[0] for key in plaud_keys}
    wanted: set[tuple[str, str]] = set()
    seen: set[tuple[str, str]] = set()
    for entry in entries:
        for cand in hotword_candidates(entry):
            key = (normalize(cand.word), normalize(cand.replaced_word))
            if len(key[0]) < 2:
                result.skipped.append(cand.word)
                continue
            if key in seen:
                continue
            seen.add(key)
            wanted.add(key)
            # A plain candidate is satisfied by any Plaud item for that word.
            present = key in plaud_keys or (not key[1] and key[0] in plaud_words)
            (result.matched if present else result.to_add).append(cand)
    wanted_words = {word for word, _ in wanted}
    for key, item in plaud_keys.items():
        if key[0] not in wanted_words:
            result.plaud_only.append(
                {
                    "word": item.get("word") or "",
                    "replaced_word": item.get("replaced_word") or "",
                    "correction_count": item.get("correction_count") or 0,
                }
            )
    return result


def fetch_plaud_hotwords(client: Any) -> list[dict[str, Any]]:
    """GET the workspace's hotwords (4.0 only, every page). Read-only."""
    return client.hotwords()
