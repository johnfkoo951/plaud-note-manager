import XCTest
@testable import PlaudNoteApp

final class PlaudWebLinkTests: XCTestCase {
    private let legacy = "0123456789abcdef0123456789abcdef"

    func testMigratedAccountPrefixesLegacyIDs() {
        XCTAssertEqual(
            PlaudWebLink.url(for: legacy, accountIsV4: true)?.absoluteString,
            "https://web.plaud.ai/file/of_\(legacy)"
        )
    }

    func testPostMigrationIDsAndPreMigrationAccountsAreUnchanged() {
        let fresh = "f_01a2000000007000a000000000000001"
        XCTAssertEqual(PlaudWebLink.webID(for: fresh, accountIsV4: true), fresh)
        XCTAssertEqual(PlaudWebLink.webID(for: legacy, accountIsV4: false), legacy)
        XCTAssertFalse(PlaudWebLink.isLegacyID("0123456789ABCDEF0123456789ABCDEF"))
    }

    func testMarkerFileDecidesGeneration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("plaud_api.json")

        XCTAssertFalse(PlaudWebLink.accountIsV4(markerPath: marker.path))
        try #"{"version": "v4", "workspace_id": "ws_x"}"#.write(to: marker, atomically: true, encoding: .utf8)
        XCTAssertTrue(PlaudWebLink.accountIsV4(markerPath: marker.path))
        try #"{"version": "v3"}"#.write(to: marker, atomically: true, encoding: .utf8)
        XCTAssertFalse(PlaudWebLink.accountIsV4(markerPath: marker.path))
    }
}
