"""Glossary ↔ Plaud Hotwords preview (core.hotwords) — parsing and classification."""

from __future__ import annotations

from core.hotwords import GlossaryEntry, diff, normalize, parse_confirmed_entries

GLOSSARY = """---
date modified: 2026-11-05
---
# 용어집

## 쓰는 법

- 한 줄에 한 항목: `- **표기** — 종류 · …`

## 인물 — 팀

- **한서진** — 인물 · 호칭: 서진 · 배우자 · 오류: 한서인, 한 서진
- **김도윤** — 인물 · 호칭: 도윤 · 본인

## 장소·기관

- **푸른숲도서관** — 장소·기관 · 오류: 푸른 숲도서관

## 검토 대기 (자동 수집)
<!-- plaud-glossary:auto -->
- **최민재** — 인물 · 출처: 11-04 (2026-11-05)
"""


def test_parses_only_confirmed_entries_with_fields() -> None:
    entries = parse_confirmed_entries(GLOSSARY)
    assert [e.term for e in entries] == ["한서진", "김도윤", "푸른숲도서관"]
    first = entries[0]
    assert first.kind == "인물"
    assert first.aliases == ("서진",)
    assert first.errors == ("한서인", "한 서진")
    assert first.section == "인물 — 팀"


def test_normalize_is_nfc_case_and_space_blind() -> None:
    decomposed = "형"  # 형 as conjoining jamo
    assert normalize(decomposed) == normalize("형")
    assert normalize("  Zotero ") == normalize("zotero")
    assert normalize("바람  빛") == "바람 빛"


def test_diff_classifies_missing_matched_and_plaud_only() -> None:
    entries = [GlossaryEntry(term="한서진"), GlossaryEntry(term="김도윤")]
    plaud = [
        {"word": "김도윤", "replaced_word": "", "correction_count": 2},
        {"word": "서진", "replaced_word": "", "correction_count": 13},
    ]
    report = diff(entries, plaud)
    assert [c.word for c in report.to_add] == ["한서진"]
    assert [c.word for c in report.matched] == ["김도윤"]
    assert [i["word"] for i in report.plaud_only] == ["서진"]


def test_one_character_spellings_are_skipped_not_proposed() -> None:
    report = diff([GlossaryEntry(term="산")], [])
    assert report.to_add == []
    assert report.skipped == ["산"]


def test_candidates_are_term_error_pairs_and_longer_call_names() -> None:
    from core.hotwords import hotword_candidates

    entry = GlossaryEntry(
        term="한서진", kind="인물", aliases=("서진", "진"), errors=("한서인", "한서진")
    )
    pairs = [(c.word, c.replaced_word) for c in hotword_candidates(entry)]
    assert pairs == [("한서진", ""), ("한서진", "한서인"), ("서진", "")]


def test_correction_pair_is_missing_even_when_the_plain_word_exists() -> None:
    entry = GlossaryEntry(term="김도윤", errors=("김도연",))
    report = diff([entry], [{"word": "김도윤", "replaced_word": ""}])
    assert [(c.word, c.replaced_word) for c in report.to_add] == [("김도윤", "김도연")]
    assert [c.word for c in report.matched] == ["김도윤"]
