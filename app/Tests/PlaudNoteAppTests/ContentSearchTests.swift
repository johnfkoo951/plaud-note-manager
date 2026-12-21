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
        XCTAssertEqual(store.contentSnippets, ["r201": "예산"])
        store.search = "새 검색"
        store.search = ""
        XCTAssertFalse(store.contentSearchRunning)
        XCTAssertTrue(store.contentSnippets.isEmpty)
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
