import Foundation

// Plaud 4.0 server features the web app gained in the 2026-12 update and the
// app now drives through the CLI: speaker renames that reach the summary and
// the name suggestions, the trash, the transcription vocabulary (Hotwords),
// and read marks. Each call is one `plaud … --json` run.

/// One entry of Plaud's transcription vocabulary.
struct PlaudHotword: Decodable, Identifiable, Equatable {
    let id: String
    let word: String
    let replacedWord: String
    let correctionCount: Int

    enum CodingKeys: String, CodingKey {
        case id, word
        case replacedWord = "replaced_word"
        case correctionCount = "correction_count"
    }

    /// "misheard → word" for a correction pair, else the word.
    var display: String { replacedWord.isEmpty ? word : "\(replacedWord) → \(word)" }
}

/// What the glossary would add to Plaud's vocabulary (`hotwords-sync`).
struct HotwordSyncPreview: Decodable, Equatable {
    struct Candidate: Decodable, Equatable, Hashable {
        let word: String
        let replacedWord: String
        let term: String

        enum CodingKeys: String, CodingKey {
            case word, term
            case replacedWord = "replaced_word"
        }

        var display: String { replacedWord.isEmpty ? word : "\(replacedWord) → \(word)" }
    }

    let status: String
    let detail: String?
    let applied: Bool?
    let added: Int?
    let entries: Int?
    let toAdd: [Candidate]
    let matched: [Candidate]

    enum CodingKeys: String, CodingKey {
        case status, detail, applied, added, entries, matched
        case toAdd = "to_add"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(String.self, forKey: .status)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        applied = try c.decodeIfPresent(Bool.self, forKey: .applied)
        added = try c.decodeIfPresent(Int.self, forKey: .added)
        entries = try c.decodeIfPresent(Int.self, forKey: .entries)
        toAdd = try c.decodeIfPresent([Candidate].self, forKey: .toAdd) ?? []
        matched = try c.decodeIfPresent([Candidate].self, forKey: .matched) ?? []
    }
}

/// What `plaud plaud-relabel --json` changed on the server.
struct PlaudRelabelResult: Decodable, Equatable {
    let status: String
    let transcript: Int
    let polished: Int
    let summary: Bool
    let names: [String]

    /// One line for the sheet: "전사 12줄 · 다듬은 전사 12줄 · 요약 반영".
    var summaryLine: String {
        guard transcript > 0 else { return "바꿀 화자를 찾지 못했습니다." }
        var parts = ["전사 \(transcript)줄"]
        if polished > 0 { parts.append("다듬은 전사 \(polished)줄") }
        if summary { parts.append("요약 반영") }
        if !names.isEmpty { parts.append("이름 제안에 추가: \(names.joined(separator: ", "))") }
        return parts.joined(separator: " · ")
    }
}

enum PlaudJSON {
    /// The JSON object in a CLI's stdout (log lines may precede it).
    static func decode<T: Decodable>(_ type: T.Type, from output: String) -> T? {
        guard let start = output.firstIndex(of: "{") else { return nil }
        return try? JSONDecoder().decode(type, from: Data(output[start...].utf8))
    }
}

extension FileStore {
    // MARK: speakers

    /// Rename speakers on Plaud the way Plaud Web does — transcript, polished
    /// copy, the names in the summary (unless `includeSummary` is off), and
    /// Plaud's name suggestions — then re-fetch the detail.
    @discardableResult
    func relabelPlaudSpeakers(
        _ fileID: String, mapping: [String: String], includeSummary: Bool = true
    ) async -> PlaudRelabelResult? {
        let pairs = mapping.compactMap { old, new -> String? in
            let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != old else { return nil }
            return "\(old)=\(trimmed)"
        }
        guard !pairs.isEmpty else { return nil }
        plaudRelabelingIDs.insert(fileID)
        defer { plaudRelabelingIDs.remove(fileID) }
        var args = ["plaud-relabel", fileID] + pairs.sorted() + ["--json"]
        if !includeSummary { args.append("--no-summary") }
        let result = PlaudJSON.decode(PlaudRelabelResult.self, from: await runPlaudOutput(args: args))
        await refetchDetail(fileID)
        if result?.names.isEmpty == false { await loadPlaudSpeakerNames() }
        return result
    }

    /// Names Plaud suggests in its speaker box (newest first).
    func loadPlaudSpeakerNames() async {
        struct Names: Decodable {
            struct Item: Decodable { let name: String }
            let names: [Item]
        }
        let output = await runPlaudOutput(args: ["speaker-names", "--json"], showError: false)
        if let decoded = PlaudJSON.decode(Names.self, from: output) {
            plaudSpeakerNames = decoded.names.map(\.name).filter { !$0.isEmpty }
        }
    }

    func deletePlaudSpeakerName(_ name: String) async {
        _ = await runPlaudOutput(args: ["speaker-name-delete", name, "--json"])
        await loadPlaudSpeakerNames()
    }

    // MARK: trash

    func moveToTrash(_ fileID: String) async {
        let output = await runPlaudOutput(args: ["trash", fileID, "--json"])
        guard output.contains("\"ok\"") else { return }
        if selectedID == fileID { selectedID = nil }
        reload()
    }

    func restoreFromTrash(_ fileID: String) async {
        let output = await runPlaudOutput(args: ["restore", fileID, "--json"])
        guard output.contains("\"ok\"") else { return }
        reload()
    }

    /// Delete for good. Callers confirm first; this cannot be undone.
    func purgeFromTrash(_ fileID: String) async {
        let output = await runPlaudOutput(args: ["purge", fileID, "--yes", "--json"])
        guard output.contains("\"ok\"") else { return }
        if selectedID == fileID { selectedID = nil }
        reload()
    }

    // MARK: read marks

    /// Opening a recording here clears Plaud's unread mark too (best effort).
    func markReadOnPlaud(_ fileID: String) {
        Task { _ = await self.runPlaudOutput(args: ["mark-read", fileID, "--json"], showError: false) }
    }

    // MARK: hotwords

    func loadHotwords() async -> [PlaudHotword]? {
        struct Items: Decodable { let items: [PlaudHotword] }
        let output = await runPlaudOutput(args: ["hotwords", "--json"], showError: false)
        return PlaudJSON.decode(Items.self, from: output)?.items
    }

    func addHotword(_ word: String, misheard: String) async -> Bool {
        var args = ["hotwords-add", word, "--json"]
        let m = misheard.trimmingCharacters(in: .whitespacesAndNewlines)
        if !m.isEmpty { args += ["--replaces", m] }
        return await runPlaudOutput(args: args).contains("\"ok\"")
    }

    func deleteHotwords(_ ids: [String]) async -> Bool {
        guard !ids.isEmpty else { return false }
        return await runPlaudOutput(args: ["hotwords-delete"] + ids + ["--json"]).contains("\"ok\"")
    }

    /// Preview (or, with `apply`, send) the glossary's missing spellings.
    func hotwordsFromGlossary(apply: Bool) async -> HotwordSyncPreview? {
        var args = ["hotwords-sync", "--json"]
        if apply { args.append("--apply") }
        return PlaudJSON.decode(
            HotwordSyncPreview.self,
            from: await runPlaudOutput(args: args, showError: apply)
        )
    }
}
