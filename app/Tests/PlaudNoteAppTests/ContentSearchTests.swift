import Combine
import class GRDB.DatabaseQueue
import class GRDB.Row
import XCTest
@testable import PlaudNoteApp

final class ContentSearchTests: XCTestCase {
    @MainActor
    func testStorePagesAndRequeriesAfterScopeChanges() async {
        let library = (0...201).map { n -> Database.MasterFile in
            let file = PlaudFileVM(row: Row([
                "id": "r\(n)", "usage_status": n == 201 ? "metadata-ready" : "unused",
                "filename": "sample", "all_tags": n == 201 ? "project/test" : "other"
            ]))
            return Database.MasterFile(file: file, folderIDs: n == 201 ? ["target"] : [])
        }
        let store = FileStore(masterFiles: library) { query, ids, limit in
            ids.prefix(limit).map { Database.SearchHit(fileID: $0, snippet: query) }
        }
        func settle() async {
            let ready = expectation(description: "latest search published")
            let subscription = store.$contentSearchRunning.first { !$0 }.sink { _ in ready.fulfill() }
            await fulfillment(of: [ready], timeout: 3)
            subscription.cancel()
        }
        store.contentSearchScope = true
        store.search = "회의"
        await settle()
        XCTAssertEqual(store.files.count, 200)
        XCTAssertTrue(store.contentSearchHasMore)
        store.showMoreSearchResults()
        await settle()
        XCTAssertEqual(store.files.count, 202)
        XCTAssertFalse(store.contentSearchHasMore)
        store.search = "예산"
        XCTAssertTrue(store.files.isEmpty)
        await settle()
        XCTAssertEqual(store.files.count, 200)
        store.sidebar = .folder("target")
        await settle()
        XCTAssertEqual(store.files.map(\.id), ["r201"])
        store.sidebar = .allFiles
        await settle()
        XCTAssertEqual(store.files.count, 200)
        store.usageStages = [.prepared]
        await settle()
        XCTAssertEqual(store.files.map(\.id), ["r201"])
        store.usageStages = []
        store.sidebar = .tagPrefix("project")
        await settle()
        XCTAssertEqual(store.contentMatches.mapValues(\.snippet), ["r201": "예산"])
        store.search = "새 검색"
        store.search = ""
        XCTAssertFalse(store.contentSearchRunning)
        XCTAssertTrue(store.contentMatches.isEmpty)
        XCTAssertFalse(store.contentSearchHasMore)
    }

    private func index() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE recording_fts USING fts5(
                    file_id UNINDEXED, title, body, tokenize='trigram')
                """)
        }
        return queue
    }

    func testScopeBeforeLimitAndStableExpansion() throws {
        let queue = try index()
        try queue.write { db in
            let all = (0...201).map { "recording-\($0)" }
            for id in all {
                try db.execute(sql: "INSERT INTO recording_fts VALUES (?, '회의록', 'plan')",
                               arguments: [id])
            }
            for query in ["회의록", "회의"] {
                let first = try Database.searchContent(
                    in: db, query: query, fileIDs: all, limit: 201)
                XCTAssertEqual(first.map(\.fileID), Array(all.prefix(201)))
                let expanded = try Database.searchContent(
                    in: db, query: query, fileIDs: all, limit: 401)
                XCTAssertEqual(expanded.map(\.fileID), all)
                let scoped = try Database.searchContent(
                    in: db, query: query, fileIDs: [all.last!], limit: 1)
                XCTAssertEqual(scoped.map(\.fileID), [all.last!])
                XCTAssertTrue(scoped.first?.snippet.contains("«\(query)»") == true)
                XCTAssertTrue(try Database.searchContent(
                    in: db, query: query, fileIDs: [], limit: 1).isEmpty)
            }
        }
    }

    func testMixedQueryAndDecomposedKoreanShowLateMatch() throws {
        let queue = try index()
        try queue.write { db in
            let body = String(repeating: "기록 ", count: 100) + "추가 예산 5%_ 증액"
            try db.execute(sql: "INSERT INTO recording_fts VALUES ('a', '회의록', ?)", arguments: [body])
            try db.execute(sql: "INSERT INTO recording_fts VALUES ('b', '회의록', '검토 중')")
            for term in ["예산", "%_"] {
                let hits = try Database.searchContent(
                    in: db, query: "회의록 \(term)".decomposedStringWithCanonicalMapping,
                    fileIDs: ["a", "b"], limit: 10)
                XCTAssertEqual(hits.map(\.fileID), ["a"])
                let snippet = try XCTUnwrap(hits.first?.snippet)
                XCTAssertTrue(snippet.contains("«\(term)»"))
                XCTAssertLessThan(snippet.count, 120)
            }
        }
    }

    func testUnindexedCacheMatchesSpeechNotJSONKeys() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE file_content(file_id TEXT, title TEXT, summary_md TEXT, transcript TEXT);
                INSERT INTO file_content VALUES ('a', '준비', NULL, '[{"start_time":0,"content":"AI 회의"}]');
                INSERT INTO file_content VALUES ('b', '기타', '요약', 'invalid');
                """)
            let hits = try Database.searchContent(
                in: db, query: "ai", fileIDs: ["a", "b"], limit: 10)
            XCTAssertEqual(hits.map(\.fileID), ["a"])
            XCTAssertTrue(hits.first?.snippet.contains("«AI»") == true)
            XCTAssertTrue(try Database.searchContent(
                in: db, query: "start_time", fileIDs: ["a", "b"], limit: 10).isEmpty)
        }
    }
}

extension ContentSearchTests {
    func testTitleTiersPhrasesAndExclusions() throws {
        let queue = try index()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO recording_fts VALUES ('body','자료 모음','예산 회의 신규사업 일정 지식 관리');
                INSERT INTO recording_fts VALUES ('mixed','예산 보충','회의에서 대화');
                INSERT INTO recording_fts VALUES ('draft','예산 회의 초안','신규사업 논의');
                INSERT INTO recording_fts VALUES ('spaced','회의 자료','예산 세부 회의');
                INSERT INTO recording_fts VALUES ('title','예산 회의','계획');
                INSERT INTO recording_fts VALUES ('exact','신규사업','검토');
                INSERT INTO recording_fts VALUES ('phrase','지식 관리','교육');
                INSERT INTO recording_fts VALUES ('reverse','관리 지식','문서');
                """)
            let all = ["body", "mixed", "draft", "spaced", "title", "exact", "phrase", "reverse"]
            func ids(_ query: String, _ limit: Int = 10) throws -> [String] {
                try Database.searchContent(in: db, query: query, fileIDs: all, limit: limit).map(\.fileID)
            }
            XCTAssertEqual(try ids("예산 회의", 1), ["title"])
            XCTAssertEqual(try ids("예산 회의 -초안"), ["title", "mixed", "spaced", "body"])
            XCTAssertEqual(try ids(#""예산 회의""#), ["title", "draft", "body"])
            XCTAssertEqual(try ids(#"예산 -"회의 초안""#), ["mixed", "title", "body", "spaced"])
            XCTAssertEqual(try ids("지식 관리"), ["phrase", "reverse", "body"])
            XCTAssertEqual(try ids(#""지식 관리""#), ["phrase", "body"])
            XCTAssertEqual(try ids("신규사업 -초안"), ["exact", "body"])
            XCTAssertEqual(try ids("신규사업 회의 -일정"), ["draft"])
            XCTAssertEqual(try ids("-초안"), [])
            XCTAssertEqual(try ids("회의 -% -_"), try ids("회의"))
        }
    }

    func testFilenameFallbackOnlyForSingleUnquotedLongWord() {
        let files = ["예산 초안 회의", "예산 회의", "Obsidian guide", "프로젝트계획"].map {
            PlaudFileVM(row: Row(["id": $0, "filename": $0]))
        }
        func found(_ query: String) -> [String] { RecordingQuery(query).filenames(in: files).files.map(\.id) }
        XCTAssertEqual(found("회의 예산 -초안"), ["예산 회의"])
        XCTAssertEqual(found(#""예산 회의""#), ["예산 회의"])
        for typo in ["obsidain", "obsidin", "obsidiian", "obsidien"] {
            XCTAssertEqual(found(typo), ["Obsidian guide"])
            XCTAssertTrue(RecordingQuery(typo).filenames(in: files).suggested)
        }
        XCTAssertEqual(found("프로젝트게획"), ["프로젝트계획"])
        for strict in ["예산안", "obsidin -회의", "obsidian2", #""obsidin""#, "obsidenx"] {
            XCTAssertTrue(found(strict).isEmpty)
        }
        XCTAssertFalse(RecordingQuery("obsidian").filenames(in: files).suggested)
    }

    func testPassagesKeepTimestampsSpeakersAndSurroundingSpeechSeparate() {
        let lines = [RecordingUtterance(start_time: 0, content: "예산", speaker: nil),
                     RecordingUtterance(start_time: 65230, content: "🎧 예산 회의", speaker: "A"),
                     RecordingUtterance(start_time: 70200, content: "결정입니다", speaker: "B"),
                     RecordingUtterance(start_time: 78000, content: "다음 안건", speaker: "C")]
        let hits = RecordingUtterance.matches(in: lines, query: RecordingQuery(#"예산 "회의 결정" -초안"#))
        XCTAssertEqual(hits.map(\.range), [0...0, 1...2])
        XCTAssertEqual(hits.map(\.coverage), [1, 2])
        let citation = hits[1].citation(in: lines, fileID: "sample", title: "회의 기록")
        XCTAssertEqual(citation, "회의 기록 · plaudnote://open?id=sample\n[1:05] A: 🎧 예산 회의\n[1:10] B: 결정입니다")
        XCTAssertTrue(RecordingUtterance.matches(in: lines, query: RecordingQuery("제목에만")).isEmpty)
    }
}

extension ContentSearchTests {
    func testGlossaryFollowsDirectFilenamesWithoutSofteningQuotes() {
        let files = ["별빛 논의", "Starlight 회의", "벌빛 회의", "별빛 회의"].map {
            PlaudFileVM(row: Row(["id": $0, "filename": $0]))
        }
        let aliases = ["별빛": ["Starlight", "벌빛"], "moon light": ["달빛"]]
        func results(_ q: String) -> [String] {
            RecordingQuery(q, aliases: aliases).filenames(in: files).files.map(\.id)
        }
        XCTAssertEqual(results("별빛 회의"), ["별빛 회의", "Starlight 회의", "벌빛 회의"])
        XCTAssertEqual(results(#""별빛" 회의"#), ["별빛 회의"])
        XCTAssertEqual(results("별빛 회의 -벌빛"), ["별빛 회의", "Starlight 회의"])
        XCTAssertEqual(RecordingQuery("Moon Light", aliases: aliases).expanded, ["달빛"])
        XCTAssertEqual(RecordingQuery("주제 Moon Light 회의", aliases: aliases).expanded, ["달빛"])
    }

    func testSemanticBridgeDecodesAndRecoversPassageWithoutKeyword() throws {
        let raw = #"{"hits":[{"file_id":"a","snippet":"대금","match":"semantic","kind":"transcript","first":1,"last":2},{"file_id":"b","match":"semantic","kind":"summary","snippet":"요약"}],"expanded":["반환"],"total":10,"indexed":9}"#
        let result = try XCTUnwrap(PlaudJSON.decode(SearchResponse.self, from: raw))
        XCTAssertTrue(result.notice?.contains("9/10") == true)
        let first = result.hits[0].native
        XCTAssertEqual(first.tier, .semantic)
        XCTAssertEqual(first.semanticRange, 1...2)
        XCTAssertNil(result.hits[1].native.semanticRange)
        let lines = ["시작", "대금을", "돌려주었습니다"].map {
            RecordingUtterance(start_time: 300, content: $0, speaker: nil)
        }
        let query = RecordingQuery("환불")
        let passages = RecordingUtterance.matches(in: lines, query: query, semantic: first.semanticRange)
        XCTAssertEqual(passages.map(\.range), [1...2])
        XCTAssertEqual(RecordingUtterance.matches(in: lines, query: query, expanded: ["대금"]).map(\.range), [1...1])
        XCTAssertTrue(RecordingUtterance.matches(in: lines, query: query, semantic: 0...9).isEmpty)
    }
}
