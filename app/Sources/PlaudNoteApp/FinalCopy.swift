import Foundation

/// What the 최종본 tab's "Copy all" puts on the clipboard — one block to paste
/// into another piece of work (a draft, a chat, a vault note) as context.
enum FinalCopy {
    struct Source {
        var title: String
        var recordedAt: Date?
        var durationMs: Double?
        var summary: String
        var transcript: String
        /// Verification notes (names, content, attribution, logic); may be empty.
        var review: String
    }

    static func all(_ s: Source) -> String {
        var parts: [String] = []
        let title = s.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { parts.append("# \(title)") }
        let meta = metaLine(s)
        if !meta.isEmpty { parts.append(meta) }
        if !s.summary.isEmpty { parts.append("## Summary\n\n\(s.summary)") }
        if !s.transcript.isEmpty { parts.append("## Final Transcript\n\n\(s.transcript)") }
        if let review = reviewSection(s.review) { parts.append(review) }
        return parts.joined(separator: "\n\n")
    }

    /// Whether — and how — the verification notes travel with "Copy all".
    /// Returns the section to append, or nil to leave them out.
    ///
    /// TODO(human): yours to decide, because it changes what lands in every
    /// downstream draft. Things to weigh:
    ///   - the review lists doubts (misheard names, shaky attributions); pasted
    ///     into another model as context, it can warn that model — or make it
    ///     repeat the doubts as if they were content;
    ///   - "Copy review" already exists for when you want the notes on their own;
    ///   - a middle way: keep only some of it, e.g. the name corrections.
    /// The placeholder below appends the notes whole, at the very end.
    static func reviewSection(_ review: String) -> String? {
        let trimmed = review.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return "## Review\n\n\(trimmed)"
    }

    /// `2026-11-04 15:47 · 1h 23m 41s · 화자: 한서진, 김도윤`
    static func metaLine(_ s: Source) -> String {
        var bits: [String] = []
        if let date = s.recordedAt { bits.append(dateFormatter.string(from: date)) }
        if let ms = s.durationMs, ms > 0 { bits.append(duration(ms)) }
        var speakers: [String] = []
        for (label, _) in SpeakerRecommender.labelledLines(s.transcript) where !speakers.contains(label) {
            speakers.append(label)
        }
        if !speakers.isEmpty { bits.append("화자: " + speakers.joined(separator: ", ")) }
        return bits.joined(separator: " · ")
    }

    private static func duration(_ ms: Double) -> String {
        let s = Int(ms / 1000)
        if s >= 3600 { return "\(s / 3600)h \((s % 3600) / 60)m \(s % 60)s" }
        if s >= 60 { return "\(s / 60)m \(s % 60)s" }
        return "\(s)s"
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()
}
