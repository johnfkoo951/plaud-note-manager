import Foundation

/// web.plaud.ai links for a recording.
///
/// Plaud 4.0 (Dec 2026) routes `/file/<v4 id>`: a migrated recording keeps its
/// 32-hex legacy id locally but is `of_<id>` on the web. The CLI records the
/// account's API generation in `data/plaud_api.json` (core/plaud_ids.py) the
/// first time the old API answers "Account migrated to 4.0".
enum PlaudWebLink {
    static let base = "https://web.plaud.ai/file/"

    static func isLegacyID(_ id: String) -> Bool {
        id.count == 32 && id.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    static func webID(for fileID: String, accountIsV4: Bool) -> String {
        accountIsV4 && isLegacyID(fileID) ? "of_\(fileID)" : fileID
    }

    static func accountIsV4(markerPath: String = PlaudCommand.projectRoot + "/data/plaud_api.json") -> Bool {
        guard let data = FileManager.default.contents(atPath: markerPath),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object["version"] as? String == "v4"
    }

    static func url(for fileID: String, accountIsV4: Bool = accountIsV4()) -> URL? {
        URL(string: base + webID(for: fileID, accountIsV4: accountIsV4))
    }
}
