import XCTest

@testable import PlaudNoteApp

final class FinalCopyTests: XCTestCase {

    private let transcript = """
    [00:00:00] 한서진: 오늘은 일정부터 정리하고 시작할게요.
    [00:01:34] 김도윤: 지난주보다 조금 나아졌어요.
    [00:01:35] 한서진: 그럼 다음 단계로 넘어가 볼까요.
    """

    private func source(review: String = "") -> FinalCopy.Source {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 11; parts.day = 4; parts.hour = 15; parts.minute = 47
        return FinalCopy.Source(
            title: "11-04 팀 정기 회의",
            recordedAt: Calendar.current.date(from: parts),
            durationMs: 5_021_000,
            summary: "요약 본문",
            transcript: transcript,
            review: review
        )
    }

    func testCopyAllCarriesTitleMetaSummaryAndTranscriptInOrder() throws {
        let text = FinalCopy.all(source())
        XCTAssertTrue(text.hasPrefix("# 11-04 팀 정기 회의\n\n"))
        XCTAssertTrue(text.contains("2026-11-04 15:47 · 1h 23m 41s · 화자: 한서진, 김도윤"),
                      "speakers listed once each, in first-seen order")
        let summary = try XCTUnwrap(text.range(of: "## Summary\n\n요약 본문"))
        let final = try XCTUnwrap(text.range(of: "## Final Transcript\n\n[00:00:00] 한서진:"))
        XCTAssertLessThan(summary.lowerBound, final.lowerBound)
    }

    func testEmptyPartsLeaveNoEmptyHeadings() {
        var s = source()
        s.summary = ""
        s.recordedAt = nil
        s.durationMs = nil
        let text = FinalCopy.all(s)
        XCTAssertFalse(text.contains("## Summary"))
        XCTAssertFalse(text.contains("\n\n\n"), "no blank gaps where a part was skipped")
        XCTAssertTrue(text.contains("화자: 한서진, 김도윤"))
    }

    func testNoReviewMeansNoReviewSection() {
        XCTAssertNil(FinalCopy.reviewSection(""))
        XCTAssertNil(FinalCopy.reviewSection("  \n "))
    }
}
