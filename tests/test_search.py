"""Full-content recording search (FTS5 trigram)."""

from pathlib import Path

from core.models import FileContent, SummaryBlock, TranscriptSegment
from core.storage import Storage


def _seed(tmp_path: Path) -> Storage:
    storage = Storage(db_path=tmp_path / "t.db")
    storage.save_content(
        FileContent(
            file_id="a",
            title="AI 에이전트 구축 회의",
            transcript=[
                TranscriptSegment(start_time=0, end_time=1000, content="메타데이터 검색 논의"),
                TranscriptSegment(start_time=1000, end_time=2000, content="vault linking plan"),
            ],
            outline=[],
            summaries=[SummaryBlock(kind="auto_sum_note", body_md="요약: 지식 관리 시스템")],
            keywords=[],
            folder_ids=[],
        ),
        now=1,
    )
    storage.save_content(
        FileContent(
            file_id="b",
            title="Jazz session",
            transcript=[TranscriptSegment(start_time=0, end_time=1, content="improvisation")],
            outline=[],
            summaries=[],
            keywords=[],
            folder_ids=[],
        ),
        now=1,
    )
    return storage


def test_search_korean_substring_in_transcript(tmp_path: Path) -> None:
    storage = _seed(tmp_path)
    hits = {h["file_id"] for h in storage.search_recordings("데이터")}  # substring of 메타데이터
    assert hits == {"a"}


def test_search_matches_title_and_summary(tmp_path: Path) -> None:
    storage = _seed(tmp_path)
    assert {h["file_id"] for h in storage.search_recordings("에이전트")} == {"a"}
    assert {h["file_id"] for h in storage.search_recordings("지식 관리")} == {"a"}
    assert {h["file_id"] for h in storage.search_recordings("improvisation")} == {"b"}


def test_search_multi_term_is_and(tmp_path: Path) -> None:
    storage = _seed(tmp_path)
    # both terms in 'a', not in 'b'
    assert {h["file_id"] for h in storage.search_recordings("에이전트 메타데이터")} == {"a"}
    # one term missing → no match
    assert storage.search_recordings("에이전트 improvisation") == []


def test_search_empty_query_returns_nothing(tmp_path: Path) -> None:
    storage = _seed(tmp_path)
    assert storage.search_recordings("   ") == []


def test_fts_miss_does_not_scan_every_transcript(tmp_path, monkeypatch) -> None:
    storage = _seed(tmp_path)
    assert storage._fts_ok

    def unexpected_scan(*args):
        raise AssertionError("a valid empty FTS result must not trigger a full scan")

    monkeypatch.setattr(storage, "_search_like", unexpected_scan)
    assert storage.search_recordings("nonexistentphrase") == []


def test_short_search_treats_sql_wildcards_literally(tmp_path) -> None:
    storage = _seed(tmp_path)
    assert storage.search_recordings("%") == []
    assert storage.search_recordings("_") == []


def test_reopening_storage_does_not_run_schema_ddl(tmp_path) -> None:
    _seed(tmp_path)
    # A concurrent SQLite reader should be able to initialize Storage without
    # introducing writes or emitting another WAL transaction.
    before = (tmp_path / "t.db").read_bytes()
    reopened = Storage(tmp_path / "t.db")
    assert reopened.search_recordings("improvisation")[0]["file_id"] == "b"
    assert (tmp_path / "t.db").read_bytes() == before


def test_reindex_counts_rows(tmp_path: Path) -> None:
    storage = _seed(tmp_path)
    assert storage.rebuild_search_index() == 2


def test_save_content_keeps_index_in_sync(tmp_path: Path) -> None:
    storage = _seed(tmp_path)
    # Re-save 'a' with new content; the old term should disappear.
    storage.save_content(
        FileContent(
            file_id="a",
            title="완전히 다른 제목",
            transcript=[TranscriptSegment(start_time=0, end_time=1, content="새로운 내용")],
            outline=[],
            summaries=[],
            keywords=[],
            folder_ids=[],
        ),
        now=2,
    )
    assert storage.search_recordings("메타데이터") == []
    assert {h["file_id"] for h in storage.search_recordings("새로운")} == {"a"}


def test_snippet_shows_title_when_body_does_not_match(tmp_path: Path) -> None:
    storage = _seed(tmp_path)
    assert "«에이전트»" in storage.search_recordings("에이전트")[0]["snippet"]
    assert "«회의»" in storage.search_recordings("회의")[0]["snippet"]
    assert "«AI»" in storage.search_recordings("ai")[0]["snippet"]


def test_short_snippet_finds_late_literal_match_even_without_fts(tmp_path: Path) -> None:
    storage = _seed(tmp_path)
    storage.save_content(
        FileContent(
            file_id="c",
            title="예산안",
            transcript=[TranscriptSegment(start_time=0, end_time=1, content="앞부분 " * 100)],
            outline=[],
            summaries=[SummaryBlock(kind="auto_sum_note", body_md="신규 예산 5%_ 증액")],
            keywords=[],
            folder_ids=[],
        ),
        now=1,
    )
    for indexed in (True, False):
        storage._fts_ok = indexed
        (hit,) = storage.search_recordings("예산안 %_")
        assert hit["file_id"] == "c"
        assert "5«%_» 증액" in hit["snippet"]
        assert len(hit["snippet"]) < 120
        assert storage.search_recordings("start_time") == []


def test_decomposed_query_matches_normalized_korean(tmp_path: Path) -> None:
    import unicodedata

    storage = _seed(tmp_path)
    for query in ("회의", "에이전트", "에이전트 관리"):
        assert storage.search_recordings(unicodedata.normalize("NFD", query)) == (
            storage.search_recordings(query)
        )
