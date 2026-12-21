import Foundation

/// Same grammar as Storage.search_recordings. Quotes group literal text, not
/// FTS expressions; an unfinished quote is useful during live composition.
struct RecordingQuery {
    private static let tokens = try! NSRegularExpression(pattern: #"(?:^|\s)(-?)(?:"([^"]*)"?|(\S+))"#)
    private(set) var terms: [String] = []
    private(set) var excluded: [String] = []
    private let quoted: Bool
    private var groups: [[String]] = []
    var expanded: [String] { groups.flatMap { $0.dropFirst() } }

    init(_ input: String, aliases: [String: [String]] = [:]) {
        let text = input.precomposedStringWithCanonicalMapping as NSString
        quoted = input.contains("\"")
        var literal: [Bool] = []
        for token in Self.tokens.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            let group = token.range(at: 2).location == NSNotFound ? 3 : 2
            let term = text.substring(with: token.range(at: group)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            if token.range(at: 1).length > 0 { excluded.append(term) }
            else {
                terms.append(term)
                literal.append(group == 2)
            }
        }
        let widths = Set(aliases.keys.map { $0.split(separator: " ").count }).sorted(by: >)
        var i = 0
        while i < terms.count {
            var count = 1
            var variants = [terms[i]]
            for width in widths where width > 0 && i + width <= terms.count {
                guard !literal[i..<(i + width)].contains(true) else { continue }
                let phrase = terms[i..<(i + width)].joined(separator: " ")
                if let matches = aliases[phrase.lowercased()] {
                    variants = [phrase] + matches
                    count = width
                    break
                }
            }
            groups.append(variants)
            i += count
        }
    }

    /// Preserve the library's date order within a tier. Never fuzzy-match a
    /// transcript, quoted text, short word, number or an exclusion.
    func filenames(in files: [PlaudFileVM]) -> (files: [PlaudFileVM], suggested: Bool) {
        guard !terms.isEmpty else { return ([], false) }
        let words = terms.map { $0.lowercased() }
        let omit = excluded.map { $0.lowercased() }
        let phrase = words.joined(separator: " ")
        var exact: [PlaudFileVM] = [], contiguous: [PlaudFileVM] = [], scattered: [PlaudFileVM] = []
        let alternatives = expanded.isEmpty ? [] : groups.map { $0.map { $0.lowercased() } }
        var synonyms: [PlaudFileVM] = []
        for file in files {
            guard let title = file.filename?.lowercased(), !omit.contains(where: title.contains) else { continue }
            if title == phrase { exact.append(file) }
            else if title.contains(phrase) { contiguous.append(file) }
            else if words.count > 1 && words.allSatisfy(title.contains) { scattered.append(file) }
            else if !alternatives.isEmpty && alternatives.allSatisfy({ $0.contains(where: title.contains) }) {
                synonyms.append(file)
            }
        }
        let matches = exact + contiguous + scattered + synonyms
        guard matches.isEmpty, !quoted, omit.isEmpty, words.count == 1,
              (5...48).contains(phrase.count), phrase.allSatisfy(\.isLetter) else { return (matches, false) }
        let target = Array(phrase)
        let suggestions = files.filter { file in
            (file.filename ?? "").lowercased().split { !$0.isLetter && !$0.isNumber }.contains {
                abs($0.count - target.count) <= 1 && Self.oneEdit(target, Array($0))
            }
        }
        return (suggestions, !suggestions.isEmpty)
    }

    /// One insertion, deletion, substitution or adjacent transposition.
    private static func oneEdit(_ lhs: [Character], _ rhs: [Character]) -> Bool {
        let (a, b) = lhs.count <= rhs.count ? (lhs, rhs) : (rhs, lhs)
        guard let i = a.indices.first(where: { a[$0] != b[$0] }) else { return true }
        if a.count < b.count { return a[i...].elementsEqual(b[(i + 1)...]) }
        if a[(i + 1)...].elementsEqual(b[(i + 1)...]) { return true }
        return i + 1 < a.count && a[i] == b[i + 1] && a[i + 1] == b[i]
            && a[(i + 2)...].elementsEqual(b[(i + 2)...])
    }
}

/// Preserve the original millisecond offsets rather than reconstructing them
/// from the rounded, potentially multiline display transcript.
struct RecordingUtterance: Decodable, Equatable {
    let start_time: Int
    let content: String
    let speaker: String?

    var timestamp: String { Database.formatMinSec(max(0, start_time) / 1000) }
    var line: String { "[\(timestamp)] \(speaker ?? ""): \(content)" }

    struct Passage: Equatable {
        let range: ClosedRange<Int>
        let coverage: Int

        func citation(in lines: [RecordingUtterance], fileID: String, title: String) -> String {
            let text = lines[range].map(\.line).joined(separator: "\n")
            return "\(title) · \(RecordingLink.url(forRecording: fileID).absoluteString)\n\(text)"
        }
    }

    /// Rebuild the same space-separated speech as the index. A quoted phrase
    /// can straddle segments: keep both timestamps and speakers in a citation.
    static func matches(in lines: [Self], query: RecordingQuery,
                        expanded: [String] = [], semantic: ClosedRange<Int>? = nil) -> [Passage] {
        guard !lines.isEmpty else { return [] }
        let text = lines.map(\.content).joined(separator: " ") as NSString
        var ends: [Int] = [], offset = 0
        for line in lines {
            offset += line.content.utf16.count
            ends.append(offset)
            offset += 1
        }
        var coverage = Array(repeating: 0, count: lines.count)
        var last = Array(lines.indices)
        for term in Set((query.terms + expanded).map({ $0.lowercased() }).filter({ !$0.isEmpty })) {
            var start = 0, i = 0, previous = -1
            while start < text.length {
                let hit = text.range(of: term, options: .caseInsensitive,
                                     range: NSRange(location: start, length: text.length - start))
                guard hit.location != NSNotFound else { break }
                while i + 1 < lines.count && ends[i] <= hit.location { i += 1 }
                var j = i
                while j + 1 < lines.count && ends[j] < NSMaxRange(hit) { j += 1 }
                if previous != i { coverage[i] += 1 }
                last[i] = max(last[i], j)
                previous = i
                start = NSMaxRange(hit)
            }
        }
        var hits = lines.indices.compactMap { i in
            coverage[i] > 0 ? Passage(range: i...last[i], coverage: coverage[i]) : nil
        }
        if let semantic, lines.indices.contains(semantic.lowerBound),
           lines.indices.contains(semantic.upperBound), !hits.contains(where: { $0.range == semantic }) {
            hits.insert(Passage(range: semantic, coverage: 0), at: 0)
        }
        return hits
    }
}

/// Only glossary hits and explicit semantic searches cross the CLI bridge.
/// Ordinary keystrokes stay on the native SQLite path.
struct SearchRequest: Encodable {
    let query: String
    let ids: [String]
    let limit: Int
    let semantic: Bool
    let expand: Bool
}

struct SearchResponse: Decodable {
    struct Hit: Decodable {
        let file_id: String
        let snippet: String
        let match: String
        let first: Int?
        let last: Int?
        let kind: String?

        var native: Database.SearchHit {
            let tier: Database.MatchTier
            switch match {
            case "exact_title": tier = .exactTitle
            case "title_phrase": tier = .titlePhrase
            case "title": tier = .title
            case "mixed": tier = .mixed
            case "glossary": tier = .glossary
            case "semantic": tier = .semantic
            default: tier = .body
            }
            var span: ClosedRange<Int>?
            if kind == "transcript", let first, let last, first >= 0 && first <= last {
                span = first...last
            }
            return Database.SearchHit(fileID: file_id, snippet: snippet, tier: tier,
                                      semanticRange: span, semanticKind: kind)
        }
    }
    let hits: [Hit]
    let expanded: [String]
    let indexed: Int?
    let total: Int?
    let warning: String?

    var notice: String? {
        if let warning { return "\(warning) · 일반 검색 결과만 표시합니다." }
        guard let indexed, let total else { return nil }
        if indexed < total { return "의미 색인 \(indexed)/\(total)건 · 돋보기 메뉴에서 색인을 갱신하세요." }
        return "의미 색인 \(indexed)건 · 유사한 후보는 원문을 확인하세요."
    }
}
