import XCTest
@testable import PlaudNoteApp

/// The app reads the CLI's `--json` answers for the Plaud 4.0 features:
/// speaker renames, Hotwords and the glossary preview.
final class Plaud4FeaturesTests: XCTestCase {
    func testRelabelResultDecodesAfterLogLinesAndSummarizes() throws {
        let output = """
        refreshing cache…
        {"status": "ok", "transcript": 12, "polished": 12, "summary": true, "names": ["한서진"]}
        """
        let result = try XCTUnwrap(PlaudJSON.decode(PlaudRelabelResult.self, from: output))
        XCTAssertEqual(result.summaryLine, "전사 12줄 · 다듬은 전사 12줄 · 요약 반영 · 이름 제안에 추가: 한서진")
    }

    func testRelabelWithNoMatchSaysSo() throws {
        let output = #"{"status": "no_match", "transcript": 0, "polished": 0, "summary": false, "names": []}"#
        let result = try XCTUnwrap(PlaudJSON.decode(PlaudRelabelResult.self, from: output))
        XCTAssertEqual(result.summaryLine, "바꿀 화자를 찾지 못했습니다.")
    }

    func testHotwordDisplaysCorrectionPairs() throws {
        struct Items: Decodable { let items: [PlaudHotword] }
        let output = """
        {"items": [
          {"id": "hw_1", "word": "김도윤", "replaced_word": "김도연", "correction_count": 4, "created_at": 1},
          {"id": "hw_2", "word": "OpenRig", "replaced_word": "", "correction_count": 0, "created_at": 2}
        ]}
        """
        let items = try XCTUnwrap(PlaudJSON.decode(Items.self, from: output)).items
        XCTAssertEqual(items.map(\.display), ["김도연 → 김도윤", "OpenRig"])
        XCTAssertEqual(items.first?.correctionCount, 4)
    }

    func testGlossaryPreviewToleratesMissingListsOnFailure() throws {
        let ok = """
        {"status": "ok", "applied": false, "added": 0, "entries": 7,
         "to_add": [{"word": "한서진", "replaced_word": "한서인", "term": "한서진"}],
         "matched": [], "plaud_only": [], "skipped": []}
        """
        let preview = try XCTUnwrap(PlaudJSON.decode(HotwordSyncPreview.self, from: ok))
        XCTAssertEqual(preview.toAdd.map(\.display), ["한서인 → 한서진"])

        let missing = #"{"status": "no_glossary", "detail": "glossary note not found"}"#
        let failed = try XCTUnwrap(PlaudJSON.decode(HotwordSyncPreview.self, from: missing))
        XCTAssertEqual(failed.status, "no_glossary")
        XCTAssertTrue(failed.toAdd.isEmpty)
    }
}
