"""Glossary ↔ Plaud Hotwords preview (core.hotwords) — parsing and classification."""

from __future__ import annotations

from core.hotwords import GlossaryEntry, diff, normalize, parse_confirmed_entries

GLOSSARY = """---
date modified: 2026-11-05
---
# 용어집

## 쓰는 법

- 한 줄에 한 항목: `- **표기** — 종류 · …`

## 인물 — 가족

- **형혜지** — 인물 · 호칭: 혜지 · 배우자 · 오류: 형의지, 형 혜지
- **구요한** — 인물 · 호칭: 요한 · 본인

## 장소·기관

- **바람빛교회** — 장소·기관 · 오류: 바람 빛교회

## 검토 대기 (자동 수집)
<!-- plaud-glossary:auto -->
- **박용선** — 인물 · 출처: 11-04 (2026-11-05)
"""


def test_parses_only_confirmed_entries_with_fields() -> None:
    entries = parse_confirmed_entries(GLOSSARY)
    assert [e.term for e in entries] == ["형혜지", "구요한", "바람빛교회"]
    first = entries[0]
    assert first.kind == "인물"
    assert first.aliases == ("혜지",)
    assert first.errors == ("형의지", "형 혜지")
    assert first.section == "인물 — 가족"


def test_normalize_is_nfc_case_and_space_blind() -> None:
    decomposed = "형"  # 형 as conjoining jamo
    assert normalize(decomposed) == normalize("형")
    assert normalize("  Zotero ") == normalize("zotero")
    assert normalize("바람  빛") == "바람 빛"


def test_diff_classifies_missing_matched_and_plaud_only() -> None:
    entries = [GlossaryEntry(term="형혜지"), GlossaryEntry(term="구요한")]
    plaud = [
        {"word": "구요한", "replaced_word": "", "correction_count": 2},
        {"word": "혜지", "replaced_word": "", "correction_count": 13},
    ]
    report = diff(entries, plaud)
    assert [c.word for c in report.to_add] == ["형혜지"]
    assert [c.word for c in report.matched] == ["구요한"]
    assert [i["word"] for i in report.plaud_only] == ["혜지"]


def test_one_character_spellings_are_skipped_not_proposed() -> None:
    report = diff([GlossaryEntry(term="산")], [])
    assert report.to_add == []
    assert report.skipped == ["산"]
