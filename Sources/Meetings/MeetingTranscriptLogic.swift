import Foundation

// Pure transcript, chunking, organization and Markdown logic for meetings.
// No audio, model, or UI dependencies, so all of it is unit-tested.

enum MeetingTranscript {
    /// Orders segments from both sources by time and joins consecutive lines
    /// from the same speaker that are less than `joinGap` seconds apart.
    /// The older, segment-level assembly: what a person reads goes through
    /// `readable`, which builds turns instead.
    static func merged(_ segments: [MeetingSegment], joinGap: TimeInterval = 2.0) -> [MeetingSegment] {
        let ordered = segments
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted(by: isOrderedBefore)
        var result: [MeetingSegment] = []
        for segment in ordered {
            var segment = segment
            segment.text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if var last = result.last, last.speaker == segment.speaker, last.speakerLabel == segment.speakerLabel, segment.start - last.end < joinGap {
                last.text += " " + segment.text
                last.end = max(last.end, segment.end)
                result[result.count - 1] = last
            } else {
                result.append(segment)
            }
        }
        return result
    }

    /// Time order; on a tie the user's own line comes first.
    private static func isOrderedBefore(_ lhs: MeetingSegment, _ rhs: MeetingSegment) -> Bool {
        if lhs.start != rhs.start { return lhs.start < rhs.start }
        return lhs.speaker == .me && rhs.speaker == .them
    }

    /// The transcript as the reader sees it, in the app, the Markdown export
    /// and search context: echoes removed, then built into turns (see
    /// `MeetingTurnBuilder.turns`), with the user's pause-punctuation style
    /// applied to each turn as dictation applies it.
    static func readable(
        _ segments: [MeetingSegment],
        punctuation: TranscriptTidier.PunctuationStyle = .standard
    ) -> [MeetingSegment] {
        let turns = MeetingTurnBuilder.turns(removingEchoes(segments))
        guard punctuation != .standard else { return turns }
        return turns.map { turn in
            var turn = turn
            turn.text = restrained(turn.text, style: punctuation)
            return turn
        }
    }

    /// The pause-punctuation style the user chose for dictation, which the
    /// meeting transcript follows too. Same key AppState stores it under.
    static var savedPunctuationStyle: TranscriptTidier.PunctuationStyle {
        TranscriptTidier.PunctuationStyle(rawValue: UserDefaults.standard.string(forKey: "punctuation_style") ?? "") ?? .standard
    }

    /// Turns are rebuilt on every transcript update while a meeting is live,
    /// but only the newest ones change; earlier turns' restrained text is
    /// reused rather than re-tagged.
    private static let restrainedCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4_000
        return cache
    }()

    private static func restrained(_ text: String, style: TranscriptTidier.PunctuationStyle) -> String {
        let key = "\(style.rawValue)\u{1}\(text)" as NSString
        if let hit = restrainedCache.object(forKey: key) { return hit as String }
        let result = TranscriptTidier.restrainPunctuation(text, style: style)
        restrainedCache.setObject(result as NSString, forKey: key)
        return result
    }

    /// A mic line shorter than this is never treated as an echo: short
    /// replies and agreement repeat the other side's words all the time.
    static let minimumEchoWords = 8
    /// Share of the mic line's words that must match the call audio in order.
    static let echoMatchRatio = 0.9

    /// Drops "You" lines that are the microphone hearing the call through the
    /// speakers. Only a near-verbatim copy of a long line counts: at least
    /// `minimumEchoWords` words, `echoMatchRatio` of them matching a "Them"
    /// line in order, and starting on the mic while that line was playing
    /// (or just after). Anything less is kept. Talking over someone,
    /// agreeing ("yes exactly, we can do that") and short replies share
    /// words with the other side by nature, and losing a line the user said
    /// is worse than keeping a rare echo.
    static func removingEchoes(_ segments: [MeetingSegment]) -> [MeetingSegment] {
        let them = segments.filter { $0.speaker == .them }.map { ($0, echoWords($0.text)) }
        guard !them.isEmpty else { return segments }
        return segments.filter { segment in
            guard segment.speaker == .me else { return true }
            let words = echoWords(segment.text)
            guard words.count >= minimumEchoWords else { return true }
            let needed = Int((Double(words.count) * echoMatchRatio).rounded(.up))
            return !them.contains { other, otherWords in
                other.start - 0.5 <= segment.start
                    && segment.start <= other.end + 1
                    && otherWords.count >= needed
                    && commonInOrder(words, otherWords) >= needed
            }
        }
    }

    private static func echoWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// Length of the longest common subsequence of two word lists.
    private static func commonInOrder(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: b.count + 1)
        var current = previous
        for word in a {
            for j in 1...b.count {
                current[j] = word == b[j - 1] ? previous[j - 1] + 1 : max(previous[j], current[j - 1])
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    /// "04:07", or "1:02:09" past the hour.
    static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    /// "[04:07] Them: …", the transcript line format the model reads.
    static func line(_ segment: MeetingSegment) -> String {
        "[\(timestamp(segment.start))] \(segment.speakerLabel ?? segment.speaker.label): \(segment.text)"
    }

    /// One line per merged segment.
    static func render(_ segments: [MeetingSegment]) -> String {
        merged(segments).map(line).joined(separator: "\n")
    }
}

/// Token accounting for the on-device model. The exact count comes from
/// `SystemLanguageModel.tokenCount(for:)` on macOS 26.4+; this conservative
/// estimate (Apple's tokenizer runs ~2.4 characters per token on English
/// speech) is the fallback and is deliberately pessimistic so a chunk never
/// overflows the 4k context.
enum MeetingTokenEstimate {
    static func conservative(_ text: String) -> Int {
        Int((Double(text.count) / 2.2).rounded(.up))
    }
}

/// Decides when enough new transcript has accumulated to fold into the
/// rolling notes, and how much of it fits in one model call.
enum MeetingChunker {
    struct Chunk: Equatable {
        var segments: [MeetingSegment]
        var text: String
        var endTime: TimeInterval
    }

    /// Takes the raw (unmerged, time-ordered) segments newer than the rolling
    /// state and returns the largest prefix whose rendered text fits
    /// `budgetTokens`. Raw segments are sentence-sized, so a long monologue
    /// still splits cleanly across chunks. Returns nil while the pending speech is still too
    /// short to be worth a model call, unless `force` is set (meeting ended).
    static func nextChunk(
        pending: [MeetingSegment],
        budgetTokens: Int,
        minimumSeconds: TimeInterval = 150,
        force: Bool = false,
        estimate: (String) -> Int = MeetingTokenEstimate.conservative
    ) -> Chunk? {
        guard let first = pending.first else { return nil }
        var taken: [MeetingSegment] = []
        var lines: [String] = []
        var tokens = 0
        for segment in pending {
            var line = MeetingTranscript.line(segment)
            var lineTokens = estimate(line) + 1
            if lineTokens > budgetTokens {
                // A single monologue longer than the whole budget: keep its
                // tail end out of this chunk by truncating it to fit.
                let keep = max(1, Int(Double(line.count) * Double(budgetTokens - tokens) / Double(lineTokens)))
                line = String(line.prefix(keep))
                lineTokens = budgetTokens - tokens
            }
            if tokens + lineTokens > budgetTokens, !taken.isEmpty { break }
            taken.append(segment)
            lines.append(line)
            tokens += lineTokens
            if tokens >= budgetTokens { break }
        }
        guard let last = taken.last else { return nil }
        let reachedBudget = tokens >= Int(Double(budgetTokens) * 0.8) || taken.count < pending.count
        let longEnough = last.end - first.start >= minimumSeconds
        guard force || reachedBudget || longEnough else { return nil }
        return Chunk(segments: taken, text: lines.joined(separator: "\n"), endTime: last.end)
    }
}

/// Where meetings land on disk, and how recurring meetings are grouped.
enum MeetingOrganizer {
    /// "2026/12 December/2026-12-01 1430 Weekly Sync.md", relative to the
    /// notes folder, so meetings sort chronologically in Finder.
    static func relativePath(title: String, startedAt: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: startedAt)
        let monthName = DateFormatter().standaloneMonthSymbols[(parts.month ?? 1) - 1]
        let year = String(format: "%04d", parts.year ?? 0)
        let month = String(format: "%02d", parts.month ?? 1)
        let stamp = String(format: "%04d-%02d-%02d %02d%02d",
                           parts.year ?? 0, parts.month ?? 1, parts.day ?? 1, parts.hour ?? 0, parts.minute ?? 0)
        return "\(year)/\(month) \(monthName)/\(stamp) \(sanitizedFilename(title)).md"
    }

    /// Strips characters Finder and Markdown tools dislike, collapses
    /// whitespace, and caps the length.
    static func sanitizedFilename(_ title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = title.unicodeScalars
            .map { forbidden.contains($0) ? " " : String($0) }
            .joined()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let trimmed = String(cleaned.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return trimmed.isEmpty ? "Meeting" : trimmed
    }

    /// A stable key for recurring meetings: the calendar series when there is
    /// one, otherwise the title with dates and numbers removed, so "Weekly
    /// Sync 12/1" and "Weekly sync (Dec 8)" share a series.
    static func seriesKey(title: String, calendarSeriesID: String?) -> String? {
        if let calendarSeriesID, !calendarSeriesID.isEmpty { return "cal:" + calendarSeriesID }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        let words = title.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { word in
                !word.isEmpty
                    && word.rangeOfCharacter(from: .decimalDigits) == nil
                    && !months.contains(where: { word.hasPrefix($0) && word.count <= 9 })
            }
        let generic: Set<String> = ["meeting", "call", "zoom", "teams", "google", "meet", "facetime", "webex", "slack", "huddle", "untitled"]
        guard words.contains(where: { !generic.contains($0) }) else { return nil }
        return "title:" + words.joined(separator: " ")
    }
}

enum MeetingMarkdown {
    static func render(
        _ record: MeetingRecord,
        includeTranscript: Bool = true,
        punctuation: TranscriptTidier.PunctuationStyle = .standard
    ) -> String {
        var out: [String] = []
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime]

        // Front matter keeps the file useful to Obsidian, scripts, and agents.
        out.append("---")
        out.append("id: \(record.id.uuidString)")
        out.append("kind: meeting")
        out.append("title: \(yamlString(record.title))")
        out.append("date: \(dateFormatter.string(from: record.startedAt))")
        out.append("duration_minutes: \(record.durationMinutes)")
        out.append("template: \(record.template.rawValue)")
        let tags = hashtags(in: record.notes?.allText ?? [])
        if !tags.isEmpty { out.append("tags: [" + tags.map(yamlString).joined(separator: ", ") + "]") }
        if let app = record.sourceApp { out.append("app: \(yamlString(app))") }
        if let event = record.calendarEventTitle { out.append("calendar_event: \(yamlString(event))") }
        if !record.attendees.isEmpty {
            out.append("attendees: [" + record.attendees.map(yamlString).joined(separator: ", ") + "]")
        }
        if let series = record.seriesKey { out.append("series: \(yamlString(series))") }
        out.append("status: \(record.status.rawValue)")
        if let summary = record.notes?.summary, !summary.isEmpty { out.append("summary: \(yamlString(summary))") }
        let actions = record.actionItems
        if !actions.isEmpty {
            out.append("action_items:")
            for item in actions {
                out.append("  - task: \(yamlString(item.task))")
                if let owner = item.owner { out.append("    owner: \(yamlString(owner))") }
            }
        }
        out.append("source: Megaphone")
        out.append("provenance: \(provenance(for: record.status))")
        out.append("---")
        out.append("")
        out.append("# \(record.title)")
        out.append("")

        if let notes = record.notes {
            if !notes.summary.isEmpty {
                out.append(notes.summary)
                out.append("")
            }
            for section in notes.sections where !section.bullets.isEmpty {
                out.append("## \(section.heading)")
                out.append(contentsOf: section.bullets.map { "- \($0)" })
                out.append("")
            }
            appendList("Decisions", notes.decisions, to: &out)
            if !notes.actionItems.isEmpty {
                out.append("## Action items")
                out.append(contentsOf: notes.actionItems.map(actionItemLine))
                out.append("")
            }
            appendList("Follow-ups", notes.followUps, to: &out)
        } else if !record.rollingState.isEmpty {
            // No final notes (model unavailable or still processing): the
            // rolling digest is still far more useful than nothing.
            for topic in record.rollingState.topics {
                out.append("## \(topic.title)")
                out.append(contentsOf: topic.points.map { "- \($0)" })
                out.append("")
            }
            appendList("Decisions", record.rollingState.decisions, to: &out)
            if !record.rollingState.actionItems.isEmpty {
                out.append("## Action items")
                out.append(contentsOf: record.rollingState.actionItems.map(actionItemLine))
                out.append("")
            }
            appendList("Open questions", record.rollingState.openQuestions, to: &out)
        }

        let userNotes = record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userNotes.isEmpty {
            out.append("## My notes")
            out.append(userNotes)
            out.append("")
        }

        if includeTranscript, !record.segments.isEmpty {
            out.append("## Transcript")
            out.append("")
            for segment in MeetingTranscript.readable(record.segments, punctuation: punctuation) {
                out.append("**[\(MeetingTranscript.timestamp(segment.start))] \(segment.speakerLabel ?? record.label(for: segment.speaker)):** \(segment.text)")
                out.append("")
            }
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
    }

    /// `#hashtags` found in note text, deduped case-insensitively (vexa's tag
    /// convention), so the folder is filterable by topic.
    static func hashtags(in texts: [String]) -> [String] {
        var seen = Set<String>()
        var tags: [String] = []
        for text in texts {
            for token in text.split(whereSeparator: { $0 == " " || $0.isNewline }) where token.hasPrefix("#") {
                let tag = token.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                guard tag.count >= 2 else { continue }
                if seen.insert(tag.lowercased()).inserted { tags.append(String(tag)) }
            }
        }
        return tags
    }

    /// Which on-device model produced the notes, recorded so a reader or agent
    /// knows the source (screenpipe's provenance idea).
    static func provenance(for status: MeetingNotesStatus) -> String {
        status == .transcriptOnly
            ? "transcript only (on-device model unavailable)"
            : "on-device (Apple Foundation Models)"
    }

    static func actionItemLine(_ item: MeetingActionItem) -> String {
        if let owner = item.owner?.trimmingCharacters(in: .whitespaces), !owner.isEmpty {
            return "- [ ] \(item.task) — \(owner)"
        }
        return "- [ ] \(item.task)"
    }

    private static func appendList(_ heading: String, _ items: [String], to out: inout [String]) {
        guard !items.isEmpty else { return }
        out.append("## \(heading)")
        out.append(contentsOf: items.map { "- \($0)" })
        out.append("")
    }

    private static func yamlString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// Fixes a few technical mishearings — "post gres" for "Postgres", "git hub"
/// for "GitHub" — once a meeting is clearly technical. Only heard forms that
/// are not real words, names or phrases belong here: an entry like "cash" ->
/// "cache" or "jason" -> "JSON" rewrites every later "cash on delivery" and
/// every colleague called Jason, however technical the call. The recognizer
/// is also biased toward these terms up front (see `MeetingVocabulary`), and
/// misheard terms in general are fixed by `MeetingTermCorrector`.
enum MeetingTermCorrection {
    /// Words whose presence marks a conversation as technical. Enough distinct
    /// ones must appear before any technical correction is applied.
    static let technicalMarkers: Set<String> = [
        "api", "apis", "server", "servers", "backend", "frontend", "endpoint", "endpoints",
        "database", "cache", "caching", "deploy", "deployment", "kubernetes", "docker",
        "latency", "async", "oauth", "webhook", "repo", "repository", "token", "json",
        "sql", "query", "integration", "mcp", "ratelimit", "throughput", "schema", "proxy",
        "pipeline", "runtime", "compiler", "kernel", "middleware", "staging", "production",
    ]
    static let markerThreshold = 3

    /// (misheard phrase, correct term), lowercased patterns, longest first so a
    /// multi-word phrase matches before its parts. High-precision only.
    static let technicalRules: [(pattern: String, replacement: String)] = [
        ("fresh discuss", "Freshdesk"), ("post gres", "Postgres"), ("git hub", "GitHub"),
    ].sorted { $0.pattern.count > $1.pattern.count }

    private static let compiled: [(regex: NSRegularExpression, replacement: String)] = technicalRules.compactMap {
        let escaped = NSRegularExpression.escapedPattern(for: $0.pattern).replacingOccurrences(of: "\\ ", with: "\\s+")
        guard let regex = try? NSRegularExpression(pattern: "\\b" + escaped + "\\b", options: [.caseInsensitive]) else { return nil }
        return (regex, $0.replacement)
    }

    /// The distinct technical markers present in a piece of text.
    static func markerHits(in text: String) -> Set<String> {
        let words = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return words.intersection(technicalMarkers)
    }

    /// Whether the accumulated marker hits clear the threshold.
    static func isTechnical(hits: Set<String>) -> Bool { hits.count >= markerThreshold }

    /// Applies the technical corrections to one line of text.
    static func correct(_ text: String) -> String {
        var result = text
        for (regex, replacement) in compiled {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
        }
        return result
    }
}

/// Deterministic, safe cleanup of a spoken line before it becomes notes:
/// drop universal filler words, collapse stutters the way dictation does, and
/// strip speech-recognition artifacts. No model, no language guess beyond fillers
/// that are filler in every language ("uh", "um", "hmm"), so it never eats a
/// real word. Pure and tested.
enum MeetingTranscriptCleanup {
    /// Fillers that are safe to remove regardless of language (Handy's
    /// UNIVERSAL_FILLER_WORDS). Deliberately excludes "er"/"mm"/"a" and the
    /// affirmation "uh-huh", which carry meaning or collide with real words.
    static let fillers: Set<String> = [
        "uh", "uhh", "uhm", "um", "umm", "erm", "hmm", "hmmm",
        // Backchannel grunts: whole lines of these ("Mm-", "Mm.", "Mhm") are
        // noise that buries the real conversation, so they're dropped too.
        "mm", "mmm", "mhm", "mmhm", "mmhmm", "mhmm", "hm",
    ]

    static func clean(_ text: String) -> String {
        // Strip bracketed ASR artifacts: [inaudible], (music), <noise>.
        var stripped = text
        for pattern in [#"\[[^\]]*\]"#, #"\([^)]*\)"#, #"<[^>]*>"#] {
            stripped = stripped.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        var kept: [Token] = []
        for token in tokenize(stripped) {
            if token.isWord {
                let lower = token.letters.lowercased()
                if fillers.contains(lower) { continue }                                  // drop filler + its trailing sep
                kept.append(token)
            } else if !kept.isEmpty {
                kept.append(token)                                                       // keep interior separators, drop leading ones
            }
        }
        var result = kept.map(\.text).joined()
        result = result.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        // Only a short function word repeated within a clause is a stutter;
        // "it. It", "five five" and "very very" are what was said.
        result = TranscriptTidier.collapseSafeRepeatedWords(in: result)
        result = result.replacingOccurrences(of: #"\s+([,.!?;:])"#, with: "$1", options: .regularExpression)
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = result.first, first.isLowercase {                                 // an utterance starts with a capital
            result = result.prefix(1).uppercased() + result.dropFirst()
        }
        return result
    }

    private struct Token { let text: String; let letters: String; var isWord: Bool { !letters.isEmpty } }

    /// Splits into word tokens (letters/digits) each carrying its trailing
    /// whitespace/punctuation, so the text can be rebuilt exactly.
    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            var word = ""
            while i < chars.count, chars[i].isLetter || chars[i].isNumber { word.append(chars[i]); i += 1 }
            var trailing = ""
            while i < chars.count, !(chars[i].isLetter || chars[i].isNumber) { trailing.append(chars[i]); i += 1 }
            tokens.append(Token(text: word + trailing, letters: word))
        }
        return tokens
    }
}

/// Domain vocabulary fed to the recognizer so it leans toward the right words
/// before it mishears them. Combined with the user's own terms and the meeting
/// attendees at the start of a call.
enum MeetingVocabulary {
    /// Common technical proper nouns and terms worth biasing toward for a
    /// technical user. Kept moderate: too many contextual strings dilute the
    /// bias.
    static let technical = glossary.joined(separator: "\n")

    /// The same terms as a list: the meeting's shipped glossary, which is
    /// also what misheard terms may be corrected toward.
    static let glossary = [
        "cache", "backend", "frontend", "endpoint", "API", "MCP", "OAuth", "webhook",
        "Kubernetes", "Docker", "Redis", "Postgres", "MySQL", "NoSQL", "GitHub", "GitLab",
        "JSON", "SQL", "nginx", "Kafka", "GraphQL", "latency", "async", "middleware",
        "Freshdesk", "Trino", "Slack", "schema", "throughput", "rate limit", "proxy",
    ] + ai

    /// AI / ML proper nouns the recogniser mangles badly ("DeepSeek" → "deep
    /// sea", "Sarvam" → "serve them", "Hugging Face" → "rugging face"). Biasing
    /// toward them heads off the error at the source.
    static let ai = [
        "Hugging Face", "DeepSeek", "Sarvam", "Qwen", "Llama", "Mistral", "Gemma", "LoRA",
        "fine-tuning", "fine-tune", "embeddings", "tokenizer", "quantization", "inference",
        "dataset", "benchmark", "eval", "RLHF", "distillation", "Claude", "GPT", "Gemini", "abliterated",
    ]
}

extension MeetingRollingState {
    /// Compact text form fed back to the model on each update.
    var promptText: String {
        var lines: [String] = []
        for topic in topics {
            lines.append("TOPIC [\(MeetingTranscript.timestamp(topic.startSeconds))] \(topic.title)")
            lines.append(contentsOf: topic.points.map { "  - \($0)" })
        }
        if !decisions.isEmpty { lines.append("DECISIONS"); lines.append(contentsOf: decisions.map { "  - \($0)" }) }
        if !actionItems.isEmpty {
            lines.append("ACTION ITEMS")
            lines.append(contentsOf: actionItems.map { "  - \($0.task)" + ($0.owner.map { " (owner: \($0))" } ?? "") })
        }
        if !openQuestions.isEmpty { lines.append("OPEN QUESTIONS"); lines.append(contentsOf: openQuestions.map { "  - \($0)" }) }
        return lines.isEmpty ? "(nothing yet)" : lines.joined(separator: "\n")
    }

    /// The digest for the final pass, with topics grouped into even time
    /// segments across the meeting (EARLY / MIDDLE / LATE…). The rolling digest
    /// accretes early topics first, so a flat list makes the model's summary
    /// lean on how the meeting opened; bucketing by start time gives the whole
    /// arc equal weight. Decisions, action items and open questions follow
    /// unchanged. Falls back to `promptText` for short meetings or when topics
    /// lack a usable time spread.
    func coverageText(duration: TimeInterval) -> String {
        let span = max(duration, topics.map(\.startSeconds).max() ?? 0)
        let segmentCount = span <= 0 ? 1 : min(4, max(2, Int((span / (15 * 60)).rounded(.up))))
        guard topics.count > 1, segmentCount > 1, span > 0 else { return promptText }

        let segLength = span / Double(segmentCount)
        var lines: [String] = []
        for i in 0..<segmentCount {
            let lo = segLength * Double(i)
            let hi = (i == segmentCount - 1) ? span + 1 : segLength * Double(i + 1)
            let inSegment = topics
                .filter { $0.startSeconds >= lo && $0.startSeconds < hi }
                .sorted { $0.startSeconds < $1.startSeconds }
            guard !inSegment.isEmpty else { continue }
            lines.append("== \(Self.segmentLabel(index: i, count: segmentCount)) "
                + "(\(MeetingTranscript.timestamp(lo))–\(MeetingTranscript.timestamp(min(hi, span))))")
            for topic in inSegment {
                lines.append("TOPIC [\(MeetingTranscript.timestamp(topic.startSeconds))] \(topic.title)")
                lines.append(contentsOf: topic.points.map { "  - \($0)" })
            }
        }
        if !decisions.isEmpty { lines.append("DECISIONS"); lines.append(contentsOf: decisions.map { "  - \($0)" }) }
        if !actionItems.isEmpty {
            lines.append("ACTION ITEMS")
            lines.append(contentsOf: actionItems.map { "  - \($0.task)" + ($0.owner.map { " (owner: \($0))" } ?? "") })
        }
        if !openQuestions.isEmpty { lines.append("OPEN QUESTIONS"); lines.append(contentsOf: openQuestions.map { "  - \($0)" }) }
        return lines.isEmpty ? promptText : lines.joined(separator: "\n")
    }

    static func segmentLabel(index: Int, count: Int) -> String {
        if count == 2 { return index == 0 ? "FIRST HALF" : "SECOND HALF" }
        if index == 0 { return "EARLY" }
        if index == count - 1 { return "LATE" }
        return count == 3 ? "MIDDLE" : "MIDDLE \(index)"
    }
}

/// Deterministic clean-up of model-written lists: the on-device model repeats
/// itself across rolling updates ("Marcus runs regression" / "Run regression
/// pass — Marcus"), so near-duplicates are merged by word overlap.
enum MeetingNotesCleanup {
    static func dedupedStrings(_ items: [String]) -> [String] {
        var kept: [(text: String, words: Set<String>)] = []
        for raw in items {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let words = significantWords(text)
            if kept.contains(where: { similarity($0.words, words) >= 0.6 }) { continue }
            kept.append((text, words))
        }
        return kept.map(\.text)
    }

    /// Repairs common model slips in an action item: an owner written into
    /// the task ("Fix bugs (owner: Priya)", "Priya: fix bugs"), and a task
    /// phrased as the question that assigned it ("Dana, can you pull …?").
    static func normalizedActionItem(_ item: MeetingActionItem) -> MeetingActionItem {
        var task = item.task.trimmingCharacters(in: .whitespacesAndNewlines)
        var owner = item.owner?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = task.range(of: #"\s*\((?:owner|assigned to|assignee)\s*:\s*([^)]+)\)\s*$"#, options: [.regularExpression, .caseInsensitive]) {
            let inner = String(task[range]).replacingOccurrences(of: #"^\s*\((?:owner|assigned to|assignee)\s*:\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: CharacterSet(charactersIn: ") "))
            if owner?.isEmpty ?? true { owner = inner }
            task.removeSubrange(range)
        }
        if let owner, !owner.isEmpty {
            for prefix in ["\(owner): ", "\(owner), can you ", "\(owner), could you ", "\(owner) will ", "\(owner) to "] {
                if task.lowercased().hasPrefix(prefix.lowercased()) {
                    task = String(task.dropFirst(prefix.count))
                    break
                }
            }
        }
        if task.hasSuffix("?") { task.removeLast() }
        task = task.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if let first = task.first, first.isLowercase { task = first.uppercased() + task.dropFirst() }
        return MeetingActionItem(task: task, owner: owner?.isEmpty == true ? nil : owner)
    }

    /// "Let's not decide today" and friends aren't decisions; the model keeps
    /// filing them as one.
    static func isNonDecision(_ text: String) -> Bool {
        let lower = text.lowercased()
        let patterns = [
            #"\b(not|n't|no)\b.{0,20}\b(decide|decided|decision)\b"#,
            #"\bdecide (later|next time|another time|async)\b"#,
            #"\b(table|tabled|park|parked|revisit)\b.{0,20}\b(it|this|that|later)\b"#,
            #"^(let's|lets) (not|wait|see)\b"#,
        ]
        return patterns.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }

    static func decisions(_ items: [String]) -> [String] {
        dedupedStrings(items).filter { !isNonDecision($0) }
    }

    /// Generic project-management filler the small model falls back to when a
    /// meeting is unclear ("What are the next steps", "How to prioritize
    /// tasks"), which is noise rather than anything said in the meeting.
    static func isGenericItem(_ text: String) -> Bool {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let norm = words.joined(separator: " ")

        let genericPhrases: Set<String> = [
            "next steps", "action items", "follow up", "follow ups", "open questions", "general discussion",
            "status update", "to be decided", "to be determined", "discuss further", "more to come", "tbd",
            "prepare for questions", "review and update documentation", "communicate with stakeholders",
            "who is responsible", "what is the status",
        ]
        if genericPhrases.contains(norm) { return true }

        // "how/what/who/when ... <generic project word>" with no specific content.
        let generic: Set<String> = [
            "steps", "responsible", "prioritize", "prioritise", "timeline", "deadline", "quality", "questions",
            "question", "tasks", "task", "documentation", "stakeholders", "process", "updates", "update",
            "progress", "status", "details", "alignment", "priorities", "completion",
        ]
        let fillers: Set<String> = ["to", "the", "a", "is", "are", "will", "should", "for", "of", "each", "and", "on", "be", "do", "we", "i", "how", "what", "who", "when", "ensure", "handle"]
        if let first = words.first, ["how", "what", "who", "when"].contains(first) {
            let content = Set(words.dropFirst()).subtracting(fillers)
            if !content.isDisjoint(with: generic), content.subtracting(generic).count <= 1 {
                return true
            }
        }

        // Process questions that stay generic even with a specific object
        // ("what are the next steps for the outbound pipeline", "how can we
        // ensure the pipeline is secure") — the object doesn't make them useful.
        let genericPrefixes = [
            "what are the next steps", "what is the next step", "what are the potential benefits",
            "what are the benefits", "how can we ensure", "how do we ensure", "how can we make sure",
            "how can we improve", "how do we improve", "how can we better", "what is the plan for",
            "what is the timeline", "how should we", "what should we do", "how can we address",
            "what are the implications", "what are the long term implications", "how will we",
        ]
        return genericPrefixes.contains { norm.hasPrefix($0) }
    }

    /// Decisions, minus any that merely restate an action item (the small model
    /// often lists the same thing under both). Keeps the action item (which
    /// carries an owner) and drops the duplicate decision.
    static func decisions(_ items: [String], excludingTasks tasks: [String]) -> [String] {
        let taskWords = tasks.map(significantWords)
        return decisions(items).filter { decision in
            let words = significantWords(decision)
            return !taskWords.contains { similarity($0, words) >= 0.6 }
        }
    }

    /// Tidies a one-line summary the small model sometimes degrades into a
    /// comma list of topics that even includes the note section names
    /// ("…, decisions, action items, and open questions"). Drops those meta
    /// fragments; leaves real prose untouched.
    static func cleanedSummary(_ text: String) -> String {
        let meta: Set<String> = [
            "decisions", "decision", "action items", "action item", "open questions", "open question",
            "follow ups", "follow-ups", "followups", "next steps", "updates", "and open questions",
        ]
        let kept = text.components(separatedBy: ", ").filter { part in
            let norm = part.lowercased()
                .replacingOccurrences(of: "and ", with: "")
                .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
            return !meta.contains(norm)
        }
        var rejoined = kept.joined(separator: ", ")
            .replacingOccurrences(of: ", .", with: ".")
            .trimmingCharacters(in: .whitespaces)
        guard !rejoined.isEmpty else { return text }
        // Restore a terminal period if dropping the trailing meta fragment took it.
        if let last = rejoined.last, !".!?".contains(last) { rejoined += "." }
        return rejoined
    }

    /// Drops generic filler and over-short entries from a model-written list.
    static func meaningful(_ items: [String], minWords: Int = 2) -> [String] {
        dedupedStrings(items).filter { item in
            !isGenericItem(item) && significantWords(item).count >= minWords
        }
    }

    /// Strips "(owner: X)" that the model sometimes leaves in note bullets.
    static func cleanedBullet(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s*\((?:owner|assigned to|assignee)\s*:[^)]*\)"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    /// Merges action items whose tasks overlap, keeping the one that names an
    /// owner (or the first).
    static func dedupedActionItems(_ items: [MeetingActionItem]) -> [MeetingActionItem] {
        var kept: [(item: MeetingActionItem, words: Set<String>)] = []
        for item in items.map(normalizedActionItem) {
            let task = item.task.trimmingCharacters(in: .whitespacesAndNewlines)
            // Drop empty, generic, one-word ("Done.", "Bugs"), and run-on
            // garbled (a whole sentence of mishearing) tasks.
            guard !task.isEmpty, !isGenericItem(task),
                  significantWords(task).count >= 2, task.split(separator: " ").count <= 18 else { continue }
            let owner = item.owner?.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = significantWords(task).subtracting(owner.map(significantWords) ?? [])
            if let index = kept.firstIndex(where: { candidate in
                let sameOwner = candidate.item.owner == nil || owner == nil
                    || candidate.item.owner?.lowercased() == owner?.lowercased()
                return sameOwner && similarity(candidate.words, words) >= 0.5
            }) {
                if kept[index].item.owner == nil, owner != nil {
                    kept[index].item.owner = owner
                }
                continue
            }
            kept.append((MeetingActionItem(task: task, owner: owner), words))
        }
        return kept.map(\.item)
    }

    /// Whether a note line carries something the user wrote themselves, so
    /// it can be shown in full strength while AI additions are quieter
    /// (Granola's black-versus-gray). Matches on word overlap with any of the
    /// user's own lines that has at least two meaningful words.
    static func isFromUserNotes(_ line: String, userNotes: String) -> Bool {
        isFromUserNotes(line, userNoteLines: userNoteLines(userNotes))
    }

    /// The user's note lines, tokenized once for repeated `isFromUserNotes`
    /// checks (one per bullet while rendering).
    static func userNoteLines(_ userNotes: String) -> [Set<String>] {
        userNotes
            .split(whereSeparator: \.isNewline)
            .map { significantWords(String($0)) }
            .filter { $0.count >= 2 }
    }

    static func isFromUserNotes(_ line: String, userNoteLines: [Set<String>]) -> Bool {
        let lineWords = significantWords(line)
        guard !lineWords.isEmpty else { return false }
        return userNoteLines.contains { noteWords in
            Double(noteWords.intersection(lineWords).count) / Double(noteWords.count) >= 0.5
        }
    }

    /// Headings that only restate the separate decision/action lists.
    static func isListHeading(_ heading: String) -> Bool {
        let lower = heading.lowercased()
        return ["action item", "decision", "next step", "open question", "follow-up", "follow up", "to-do", "todo"]
            .contains { lower.contains($0) }
    }

    /// Drops owners the model made up: an owner must appear in the transcript
    /// chunk or among names already known for this meeting.
    static func groundedOwners(_ items: [MeetingActionItem], transcript: String, knownNames: [String]) -> [MeetingActionItem] {
        let haystack = transcript.lowercased()
        let known = Set(knownNames.map { $0.lowercased() })
        return items.map { item in
            guard let owner = item.owner, !owner.isEmpty else { return item }
            let lower = owner.lowercased()
            let firstName = lower.split(separator: " ").first.map(String.init) ?? lower
            if known.contains(lower) || known.contains(firstName) || haystack.contains(firstName) { return item }
            return MeetingActionItem(task: item.task, owner: nil)
        }
    }

    private static let stopWords: Set<String> = [
        "the", "a", "an", "to", "of", "for", "and", "on", "in", "by", "with", "is", "are", "be", "will", "next", "week",
    ]

    static func significantWords(_ text: String) -> Set<String> {
        Set(text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 1 && !stopWords.contains($0) }
            .map { word in
                // Light stemming so "runs"/"run" and "fixes"/"fix" match.
                if word.hasSuffix("es"), word.count > 4 { return String(word.dropLast(2)) }
                if word.hasSuffix("s"), word.count > 3 { return String(word.dropLast()) }
                return word
            })
    }

    static func similarity(_ lhs: Set<String>, _ rhs: Set<String>) -> Double {
        guard !lhs.isEmpty || !rhs.isEmpty else { return 1 }
        let smaller = Double(min(lhs.count, rhs.count))
        guard smaller > 0 else { return 0 }
        return Double(lhs.intersection(rhs).count) / smaller
    }
}

/// Finds what a question is about across saved meetings and packs the most
/// relevant parts into a context small enough for the on-device model.
enum MeetingRetrieval {
    /// Words that carry no topic in a question.
    private static let questionWords: Set<String> = [
        "what", "when", "who", "whom", "which", "why", "how", "did", "do", "does", "we", "i", "me", "my", "our",
        "us", "you", "they", "about", "say", "said", "talk", "talked", "discuss", "discussed", "meeting", "meetings",
        "call", "calls", "last", "this", "that", "there", "any", "anything", "was", "were", "has", "have", "had",
        "tell", "remind", "summarize", "summary", "agree", "agreed", "decide", "decided", "yesterday", "today",
        "week", "month",
    ]

    static func terms(in question: String) -> Set<String> {
        MeetingNotesCleanup.significantWords(question).subtracting(questionWords)
    }

    /// "today", "yesterday", "this week", "last week", "this month" narrow the
    /// search to those dates.
    static func dateWindow(for question: String, now: Date = Date(), calendar: Calendar = .current) -> DateInterval? {
        let lower = question.lowercased()
        let startOfToday = calendar.startOfDay(for: now)
        if lower.contains("yesterday"), let start = calendar.date(byAdding: .day, value: -1, to: startOfToday) {
            return DateInterval(start: start, end: startOfToday)
        }
        if lower.contains("today") {
            return DateInterval(start: startOfToday, end: now.addingTimeInterval(1))
        }
        if lower.contains("last week"),
           let thisWeek = calendar.dateInterval(of: .weekOfYear, for: now),
           let start = calendar.date(byAdding: .weekOfYear, value: -1, to: thisWeek.start) {
            return DateInterval(start: start, end: thisWeek.start)
        }
        if lower.contains("this week"), let thisWeek = calendar.dateInterval(of: .weekOfYear, for: now) {
            return DateInterval(start: thisWeek.start, end: now.addingTimeInterval(1))
        }
        if lower.contains("this month"), let month = calendar.dateInterval(of: .month, for: now) {
            return DateInterval(start: month.start, end: now.addingTimeInterval(1))
        }
        return nil
    }

    /// Meetings most likely to answer `question`, best first. Title and
    /// people matches weigh most, then notes, then transcript; ties go to the
    /// more recent meeting. With no topical words, the most recent meetings.
    static func rank(_ meetings: [MeetingRecord], question: String, now: Date = Date(), limit: Int = 4) -> [MeetingRecord] {
        var pool = meetings
        if let window = dateWindow(for: question, now: now) {
            pool = pool.filter { window.contains($0.startedAt) }
        }
        let wanted = terms(in: question)
        guard !wanted.isEmpty else {
            return Array(pool.sorted { $0.startedAt > $1.startedAt }.prefix(limit))
        }
        let scored: [(MeetingRecord, Double)] = pool.compactMap { record in
            let title = MeetingNotesCleanup.significantWords(record.title)
            let people = MeetingNotesCleanup.significantWords(record.attendees.joined(separator: " "))
            let notesText = ([record.userNotes] + (record.notes?.allText ?? [])).joined(separator: " ")
            let notesWords = MeetingNotesCleanup.significantWords(notesText)
            let transcriptWords = MeetingNotesCleanup.significantWords(record.segments.map(\.text).joined(separator: " "))
            var score = 0.0
            for term in wanted {
                if title.contains(term) { score += 3 }
                if people.contains(term) { score += 3 }
                if notesWords.contains(term) { score += 2 }
                if transcriptWords.contains(term) { score += 1 }
            }
            guard score > 0 else { return nil }
            let ageDays = max(0, now.timeIntervalSince(record.startedAt) / 86_400)
            return (record, score + 1 / (1 + ageDays))
        }
        guard !scored.isEmpty else {
            // Nothing mentions the topic words ("what happened?"): recent ones.
            return Array(pool.sorted { $0.startedAt > $1.startedAt }.prefix(limit))
        }
        return Array(scored.sorted { $0.1 > $1.1 }.map(\.0).prefix(limit))
    }

    /// One meeting as compact context: its notes, then transcript lines that
    /// mention the question's words, cut to `maxCharacters`.
    static func contextBlock(
        for record: MeetingRecord,
        terms: Set<String>,
        maxCharacters: Int,
        punctuation: TranscriptTidier.PunctuationStyle = .standard
    ) -> String {
        var lines: [String] = []
        let date = record.startedAt.formatted(date: .abbreviated, time: .shortened)
        lines.append("MEETING: \(record.title) — \(date)\(record.sourceApp.map { " (\($0))" } ?? "")")
        if !record.attendees.isEmpty { lines.append("PEOPLE: " + record.attendees.joined(separator: ", ")) }
        if let notes = record.notes {
            if !notes.summary.isEmpty { lines.append("SUMMARY: " + notes.summary) }
            for section in notes.sections { lines.append("\(section.heading.uppercased()): " + section.bullets.joined(separator: "; ")) }
            if !notes.decisions.isEmpty { lines.append("DECISIONS: " + notes.decisions.joined(separator: "; ")) }
            if !notes.actionItems.isEmpty {
                lines.append("ACTION ITEMS: " + notes.actionItems.map { $0.task + ($0.owner.map { " (\($0))" } ?? "") }.joined(separator: "; "))
            }
        } else if !record.rollingState.isEmpty {
            lines.append(record.rollingState.promptText)
        }
        if !record.userNotes.isEmpty { lines.append("MY NOTES: " + record.userNotes.replacingOccurrences(of: "\n", with: "; ")) }

        let merged = MeetingTranscript.readable(record.segments, punctuation: punctuation)
        let relevant = terms.isEmpty ? [] : merged.filter { !MeetingNotesCleanup.significantWords($0.text).isDisjoint(with: terms) }
        if !relevant.isEmpty {
            lines.append("RELEVANT TRANSCRIPT:")
            lines.append(contentsOf: relevant.map(MeetingTranscript.line))
        }
        var block = lines.joined(separator: "\n")
        if block.count > maxCharacters {
            block = String(block.prefix(maxCharacters)) + "…"
        }
        return block
    }

    /// The most recent earlier meeting in the same series, for a "last time"
    /// brief when a recurring meeting starts.
    static func previousInSeries(of seriesKey: String?, before date: Date, in meetings: [MeetingRecord]) -> MeetingRecord? {
        guard let seriesKey else { return nil }
        return meetings
            .filter { $0.seriesKey == seriesKey && $0.startedAt < date && ($0.notes != nil || !$0.rollingState.isEmpty) }
            .max { $0.startedAt < $1.startedAt }
    }
}

/// Agent-readable files at the root of the notes folder, regenerated after
/// every change. With these, Claude Code, Codex, or any agent pointed at the
/// folder can answer questions about the user's meetings straight from disk:
/// AGENTS.md explains the layout, index.json has every meeting's structured
/// data, and the Markdown rollups cover action items and people.
enum MeetingLibraryIndex {
    struct Entry: Codable, Equatable {
        var id: String
        var title: String
        var date: String
        var durationMinutes: Int
        var app: String?
        var attendees: [String]
        var series: String?
        var status: String
        var summary: String
        var decisions: [String]
        var actionItems: [MeetingActionItem]
        var openQuestions: [String]
        var path: String?

        enum CodingKeys: String, CodingKey {
            case id, title, date, app, attendees, series, status, summary, decisions, path
            case durationMinutes = "duration_minutes"
            case actionItems = "action_items"
            case openQuestions = "open_questions"
        }
    }

    private static let isoFormatter = ISO8601DateFormatter()
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func entry(for record: MeetingRecord) -> Entry {
        Entry(
            id: record.id.uuidString,
            title: record.title,
            date: isoFormatter.string(from: record.startedAt),
            durationMinutes: record.durationMinutes,
            app: record.sourceApp,
            attendees: record.attendees,
            series: record.seriesKey,
            status: record.status.rawValue,
            summary: record.notes?.summary ?? "",
            decisions: record.notes?.decisions ?? record.rollingState.decisions,
            actionItems: record.actionItems,
            openQuestions: record.notes?.followUps ?? record.rollingState.openQuestions,
            path: record.markdownPath
        )
    }

    /// All callers pass records newest first.
    static func newestFirst(_ records: [MeetingRecord]) -> [MeetingRecord] {
        records.sorted { $0.startedAt > $1.startedAt }
    }

    static func json(_ records: [MeetingRecord]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let entries = records.map(entry)
        let data = (try? encoder.encode(["meetings": entries])) ?? Data("{\"meetings\":[]}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    static func indexMarkdown(_ records: [MeetingRecord]) -> String {
        var out = ["# Meetings", "", "Newest first. Each title links to the full notes and transcript.", ""]
        out.append("| Date | Meeting | People | Summary |")
        out.append("| --- | --- | --- | --- |")
        for record in records {
            let date = dayString(record.startedAt)
            let title = record.markdownPath.map { "[\(cell(record.title))](\(linkPath($0)))" } ?? cell(record.title)
            let people = cell(record.attendees.joined(separator: ", "))
            let summary = cell(record.notes?.summary ?? record.rollingState.topics.first?.title ?? "")
            out.append("| \(date) | \(title) | \(people) | \(summary) |")
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// Every action item, newest meeting first, as a task list.
    static func actionItemsMarkdown(_ records: [MeetingRecord]) -> String {
        var out = ["# Action items", "", "From every meeting, newest first. Owners appear after the dash.", ""]
        for record in records {
            let items = record.actionItems
            guard !items.isEmpty else { continue }
            let heading = record.markdownPath.map { "[\(record.title)](\(linkPath($0)))" } ?? record.title
            out.append("## \(dayString(record.startedAt)) — \(heading)")
            out.append(contentsOf: items.map(MeetingMarkdown.actionItemLine))
            out.append("")
        }
        if out.count == 4 { out.append("No action items yet.") }
        return out.joined(separator: "\n") + "\n"
    }

    /// Each person and the meetings they were in.
    static func peopleMarkdown(_ records: [MeetingRecord]) -> String {
        var byPerson: [String: [MeetingRecord]] = [:]
        for record in records {
            for person in record.attendees { byPerson[person, default: []].append(record) }
        }
        var out = ["# People", "", "Everyone who has been in a meeting, with the meetings they joined (newest first).", ""]
        for person in byPerson.keys.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
            out.append("## \(person)")
            for record in byPerson[person]! {
                let title = record.markdownPath.map { "[\(record.title)](\(linkPath($0)))" } ?? record.title
                out.append("- \(dayString(record.startedAt)) — \(title)")
            }
            out.append("")
        }
        if byPerson.isEmpty { out.append("No attendees recorded yet. Connect a calendar in Megaphone to fill this in.") }
        return out.joined(separator: "\n") + "\n"
    }

    static let agentsMarkdown = """
    # Megaphone meeting library

    This folder is written by Megaphone, an on-device meeting note taker for macOS. It is meant to be read by \
    people and by AI agents (Claude Code, Codex, Cursor, …). Everything was transcribed and summarized on this Mac.

    ## Layout

    - `index.json` — every meeting as structured data: id, title, ISO date, duration, app, attendees, series, \
    status, summary, decisions, action items (task + owner), open questions, and `path` to its Markdown file. \
    **Start here** to find the right meetings, then open only the files you need.
    - `index.md` — the same list as a table.
    - `action-items.md` — every action item across meetings, newest first.
    - `people.md` — each person and the meetings they were in.
    - `YYYY/MM Month/YYYY-MM-DD HHmm Title.md` — one file per meeting: YAML front matter, the notes (summary, \
    themed sections, decisions, action items, follow-ups), the user's own notes under "My notes", and the \
    transcript under "Transcript" when enabled.

    ## Conventions

    - In transcripts, **You** is the owner of this library (their microphone) and **Them** is everyone else on the \
    call (the call's audio). Attendee names come from the calendar when there was an event.
    - Lines look like `**[mm:ss] Them:** text`; timestamps are minutes into the meeting.
    - "My notes" is what the user typed during the meeting — treat it as what mattered most to them.
    - `status: transcriptOnly` means AI notes couldn't be written; rely on the transcript.
    - Files are regenerated by Megaphone. Don't edit them in place; write anything new elsewhere.

    ## Answering questions

    Find candidates in `index.json` (by title, attendees, date, summary), read those meetings' files, quote \
    transcript lines when precision matters, and name the meeting and date you got each answer from.
    """

    static let claudeMarkdown = """
    @AGENTS.md
    """

    private static func dayString(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    /// Relative Markdown link to a file path with spaces.
    static func linkPath(_ path: String) -> String {
        "<" + path + ">"
    }

    private static func cell(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")
    }
}

/// Turns per-poll "is this app in a call?" samples into call start and end
/// events: a call starts after `startAfter` consecutive positive polls (so a
/// mic preview or a notification blip doesn't count) and ends after
/// `endAfter` consecutive negative ones (call apps briefly let go of the mic
/// when the user switches devices).
struct CallDebouncer {
    let startAfter: Int
    let endAfter: Int

    private struct Track {
        var positives = 0
        var negatives = 0
        var active = false
    }

    private var tracks: [String: Track] = [:]

    init(startAfter: Int, endAfter: Int) {
        self.startAfter = startAfter
        self.endAfter = endAfter
    }

    /// Apps currently considered in a call.
    var active: Set<String> { Set(tracks.filter { $0.value.active }.keys) }

    mutating func update(detected: Set<String>) -> (started: [String], ended: [String]) {
        var started: [String] = []
        var ended: [String] = []
        for id in Set(tracks.keys).union(detected).sorted() {
            var track = tracks[id] ?? Track()
            if detected.contains(id) {
                track.positives += 1
                track.negatives = 0
                if !track.active, track.positives >= startAfter {
                    track.active = true
                    started.append(id)
                }
            } else {
                track.negatives += 1
                track.positives = 0
                if track.active, track.negatives >= endAfter {
                    track.active = false
                    ended.append(id)
                }
            }
            tracks[id] = (track.active || track.positives > 0) ? track : nil
        }
        return (started, ended)
    }
}

/// What to do when a call is detected.
enum MeetingAutoStartDecision: Equatable {
    case record
    case ask
    case ignore

    /// Native call apps record on their own when automatic notes are on. A
    /// browser on its own isn't proof of a meeting (it could be a voice
    /// message or dictation), so it records only when the calendar has a
    /// meeting with a join link right now, and asks otherwise.
    static func decide(
        notesEnabled: Bool,
        idle: Bool,
        appExcluded: Bool,
        autoStart: Bool,
        isBrowser: Bool,
        calendarHasMeetingLink: Bool
    ) -> MeetingAutoStartDecision {
        guard notesEnabled, idle, !appExcluded else { return .ignore }
        if autoStart, !isBrowser || calendarHasMeetingLink { return .record }
        return .ask
    }
}

/// Fixing a misheard word in a saved meeting.
enum MeetingCorrection {
    /// Replaces `heard` with `correct` (whole words, any case) everywhere the
    /// meeting shows text: transcript, notes, digest, action-item owners, and
    /// the title.
    static func apply(heard: String, correct: String, to record: MeetingRecord) -> MeetingRecord {
        let heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let correct = correct.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty, !correct.isEmpty, heard.lowercased() != correct.lowercased() else { return record }
        let mappings = [TranscriptTidier.CorrectionMapping(spoken: heard, replacement: correct)]
        func fix(_ text: String) -> String { TranscriptTidier.apply(corrections: mappings, to: text) }
        func fix(_ item: MeetingActionItem) -> MeetingActionItem {
            MeetingActionItem(task: fix(item.task), owner: item.owner.map(fix))
        }

        var record = record
        record.title = fix(record.title)
        record.attendees = record.attendees.map(fix)
        record.segments = record.segments.map { segment in
            var segment = segment
            segment.text = fix(segment.text)
            return segment
        }
        record.rollingState.topics = record.rollingState.topics.map {
            MeetingTopic(title: fix($0.title), points: $0.points.map(fix), startSeconds: $0.startSeconds)
        }
        record.rollingState.decisions = record.rollingState.decisions.map(fix)
        record.rollingState.actionItems = record.rollingState.actionItems.map(fix)
        record.rollingState.openQuestions = record.rollingState.openQuestions.map(fix)
        if var notes = record.notes {
            notes.title = fix(notes.title)
            notes.summary = fix(notes.summary)
            notes.sections = notes.sections.map { MeetingNotesSection(heading: fix($0.heading), bullets: $0.bullets.map(fix)) }
            notes.decisions = notes.decisions.map(fix)
            notes.actionItems = notes.actionItems.map(fix)
            notes.followUps = notes.followUps.map(fix)
            record.notes = notes
        }
        return record
    }
}

/// The part of a calendar event the title resolver needs (no EventKit types,
/// so it stays pure and testable). Built from a MeetingCalendarEvent.
struct CalendarMatch: Equatable {
    var title: String
    var attendees: [String]
    var seriesID: String?
    /// The event only brushes the moment the call started (joined before it
    /// began, after it ended, or in its last minutes), so it may well be a
    /// neighbouring meeting. See `MeetingTitleResolver.isWeakMatch`.
    var isWeakMatch = false
}

/// A meeting's identity when it starts: title, where the title came from, and
/// the attendees we're confident about.
struct ResolvedMeetingIdentity: Equatable {
    var title: String
    var titleSource: MeetingTitleSource
    var attendees: [String]
    var calendarEventTitle: String?
    var seriesID: String?
}

/// Decides what a meeting is called, from the calendar event believed to be
/// this call (ongoing and plausible, or nil), the call app's on-screen window
/// title (or nil), and a time-based fallback. Attendees are only taken from a
/// calendar event — never guessed.
///
/// The rule, in order:
/// 1. A window title that carries no information of its own (a bare app or
///    browser name, a room code or meeting number, a tab playing audio with
///    glyphs or emoji in its title) is ignored entirely.
/// 2. A calendar event matched by time is kept, title and attendees, even
///    when the window title shares no word with it: the call window often
///    shows something else (another tab in front, the app's own name).
/// 3. Only a specific window title that disagrees with the event AND a weak
///    match (the event barely overlaps the call's start, so it may be the
///    neighbouring meeting) lets the screen win; then the event's attendees
///    are dropped so the call never inherits the wrong people.
/// 4. With no event, a specific window title names the call; otherwise the
///    time-based fallback does.
enum MeetingTitleResolver {
    static func resolve(event: CalendarMatch?, windowTitle: String?, fallback: String) -> ResolvedMeetingIdentity {
        let window = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let specificWindow = window.flatMap { isUninformativeWindowTitle($0) ? nil : $0 }
        if let event {
            if let specificWindow, event.isWeakMatch, !sharesWords(specificWindow, event.title) {
                return ResolvedMeetingIdentity(title: specificWindow, titleSource: .generic, attendees: [], calendarEventTitle: nil, seriesID: nil)
            }
            return ResolvedMeetingIdentity(title: event.title, titleSource: .calendar, attendees: event.attendees,
                                           calendarEventTitle: event.title, seriesID: event.seriesID)
        }
        if let specificWindow {
            return ResolvedMeetingIdentity(title: specificWindow, titleSource: .generic, attendees: [], calendarEventTitle: nil, seriesID: nil)
        }
        return ResolvedMeetingIdentity(title: fallback, titleSource: .generic, attendees: [], calendarEventTitle: nil, seriesID: nil)
    }

    /// A call that starts within this long of an event's end is more likely
    /// the next meeting (joined early) than a late join to this one.
    static let weakMatchTail: TimeInterval = 5 * 60

    /// Whether a time-matched event only brushes the call's start: the call
    /// began before the event did (early join), after it ended (overrun
    /// grace), or within its last `weakMatchTail`. Squarely inside the event
    /// is a strong match.
    static func isWeakMatch(eventStart: Date, eventEnd: Date, callStart: Date) -> Bool {
        callStart < eventStart || callStart >= eventEnd.addingTimeInterval(-weakMatchTail)
    }

    /// Words that, on their own, only name a call app, a browser or generic
    /// chrome. A title made of nothing else says nothing about the meeting.
    private static let chromeWords: Set<String> = [
        "zoom", "workplace", "meeting", "meetings", "google", "meet", "microsoft", "teams", "webex", "cisco",
        "slack", "huddle", "facetime", "discord", "skype", "whereby", "call", "video", "chrome", "safari",
        "firefox", "edge", "brave", "arc", "opera", "vivaldi", "browser", "new", "tab", "untitled", "window",
        "home", "personal", "work", "join", "start", "room", "id",
    ]

    /// True for window titles that carry no information about which meeting
    /// this is: empty, only app/browser/chrome words, Meet room codes
    /// ("abc-defg-hij") or meeting numbers, or titles with playback glyphs or
    /// emoji (a browser tab playing audio, a status prefix).
    static func isUninformativeWindowTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let glyphs: Set<Character> = ["●", "◉", "♪", "♫"]
        if trimmed.contains(where: glyphs.contains) { return true }
        // Emoji and media-control symbols; plain digits, '#' and '*' also
        // carry the emoji property, so only scalars past ASCII count.
        if trimmed.unicodeScalars.contains(where: { $0.value > 0x7F && ($0.properties.isEmojiPresentation || $0.properties.isEmoji) }) {
            return true
        }
        let tokens = trimmed.lowercased().split(whereSeparator: { $0.isWhitespace || "-|:·,()[]".contains($0) }).map(String.init)
        // Re-join to spot Meet room codes, which the split above takes apart.
        if trimmed.lowercased().range(of: #"\b[a-z]{3}-[a-z]{4}-[a-z]{3}\b"#, options: .regularExpression) != nil {
            let rest = trimmed.lowercased().replacingOccurrences(of: #"\b[a-z]{3}-[a-z]{4}-[a-z]{3}\b"#, with: " ", options: .regularExpression)
            return isUninformativeWindowTitle(rest)
        }
        return tokens.allSatisfy { token in
            chromeWords.contains(token) || token.allSatisfy(\.isNumber) || token.allSatisfy(\.isPunctuation)
        }
    }

    private static func sharesWords(_ a: String, _ b: String) -> Bool {
        !MeetingNotesCleanup.significantWords(a).isDisjoint(with: MeetingNotesCleanup.significantWords(b))
    }
}
