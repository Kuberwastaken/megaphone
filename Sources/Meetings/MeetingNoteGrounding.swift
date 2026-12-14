import Foundation

// Checks model-written note lines against the transcript they came from, and
// the rules that keep decisions, tasks and follow-ups honest. Cheap, local
// and deterministic: content-word overlap, no model calls. Pure and tested.

enum MeetingGrounding {
    /// One transcript line as the model read it: "[04:07] Speaker 2: …".
    struct Line: Equatable, Sendable {
        var seconds: TimeInterval
        var speaker: String
        var text: String
    }

    static func parse(_ transcript: String) -> [Line] {
        transcript.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = String(raw)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]"),
                  let seconds = MeetingNoteText.seconds(fromTimestamp: String(line[line.index(after: line.startIndex)..<close])) else { return nil }
            let rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard let colon = rest.range(of: ": ") else { return nil }
            return Line(seconds: seconds, speaker: String(rest[..<colon.lowerBound]), text: String(rest[colon.upperBound...]))
        }
    }

    /// Words that carry no checkable content: function words, and the
    /// reporting verbs the model wraps every note in ("discussed", "mentioned").
    static let stopWords: Set<String> = [
        "the", "a", "an", "and", "or", "but", "if", "then", "so", "to", "of", "for", "on", "in", "at", "by", "with",
        "from", "into", "about", "as", "is", "are", "was", "were", "be", "been", "being", "am", "do", "does", "did",
        "done", "have", "has", "had", "will", "would", "should", "could", "can", "may", "might", "must", "shall",
        "this", "that", "these", "those", "it", "its", "they", "them", "their", "he", "she", "him", "her", "his",
        "we", "us", "our", "you", "your", "i", "me", "my", "mine", "who", "whom", "which", "what", "when", "where",
        "why", "how", "there", "here", "also", "just", "very", "really", "some", "any", "all", "more", "most",
        "other", "such", "not", "no", "yes", "than", "too", "up", "out", "over", "again", "only", "own", "same",
        "speaker", "speakers", "meeting", "call", "discuss", "discussed", "discussing", "discussion", "mention",
        "mentioned", "mentions", "talk", "talked", "talking", "said", "say", "says", "saying", "ask", "asked",
        "asks", "explain", "explained", "explains", "note", "noted", "notes", "share", "shared", "shares",
        "suggest", "suggested", "suggests", "highlight", "highlighted", "regarding", "need", "needs", "needed",
        "want", "wants", "wanted", "going", "think", "thinks", "thought", "like", "thing", "things", "get", "gets",
        "got", "make", "makes", "made", "let", "lets", "okay", "ok", "yeah", "right", "well", "know", "mean",
        "kind", "sort", "actually", "basically", "something", "someone", "anything", "everyone", "team",
        "person", "people", "one", "two", "able", "use", "using", "used", "way", "lot", "bit", "part",
    ]

    /// Lower-cased content words of `text`, in order, without repeats.
    static func contentWords(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { word in
                (word.count >= 3 || word.contains(where: \.isNumber)) && !stopWords.contains(word)
            }
            .filter { seen.insert($0).inserted }
    }

    /// The same word, allowing for inflection: exact, or a shared five-letter
    /// stem ("deploy"/"deployment"), or a plural.
    static func sameWord(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        if lhs.count >= 5, rhs.count >= 5, lhs.prefix(5) == rhs.prefix(5) { return true }
        return lhs + "s" == rhs || rhs + "s" == lhs
    }

    struct Support: Equatable {
        /// Content words of the claim found in the transcript lines.
        var matched: Int
        /// Content words in the claim.
        var total: Int
        /// The line sharing the most words with the claim.
        var bestLine: Int?

        var score: Double { total == 0 ? 0 : Double(matched) / Double(total) }
        /// At least two content words, and at least half of them, appear in
        /// the transcript. A claim with fewer words is a fragment.
        var isSupported: Bool { total >= 2 && matched >= 2 && score >= 0.5 }
    }

    /// How well `claim` is supported by `lines`. Ties for the best line go to
    /// `speaker`'s own lines, then to the earliest.
    static func support(_ claim: String, in lines: [Line], preferring speaker: String? = nil) -> Support {
        let words = contentWords(claim)
        guard !words.isEmpty, !lines.isEmpty else { return Support(matched: 0, total: words.count, bestLine: nil) }
        let lineWords = lines.map { contentWords($0.text) }
        let all = lineWords.flatMap { $0 }
        let matched = words.filter { word in all.contains { sameWord(word, $0) } }.count
        var best: (index: Int, count: Int, preferred: Bool)?
        for (index, candidate) in lineWords.enumerated() {
            let count = words.filter { word in candidate.contains { sameWord(word, $0) } }.count
            guard count > 0 else { continue }
            let preferred = speaker != nil && lines[index].speaker == speaker
            if best == nil || count > best!.count || (count == best!.count && preferred && !best!.preferred) {
                best = (index, count, preferred)
            }
        }
        return Support(matched: matched, total: words.count, bestLine: best?.index)
    }

    /// Words that look like names or products — capitalised mid-sentence, or
    /// acronyms — and appear neither in the transcript nor among `allowed`.
    /// The model fills gaps with plausible names (the call app, a channel, a
    /// colleague); a line that names something the speakers never said is
    /// not grounded.
    static func unsupportedNames(_ claim: String, in lines: [Line], allowed: [String]) -> [String] {
        let haystack = (lines.map { $0.speaker + " " + $0.text } + allowed).joined(separator: " ").lowercased()
        let spoken = Set(contentWords(haystack))
        let ordinary: Set<String> = [
            "I", "You", "Them", "Speaker", "In-room", "OK", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday",
            "Saturday", "Sunday", "January", "February", "March", "April", "May", "June", "July", "August",
            "September", "October", "November", "December",
        ]
        var unsupported: [String] = []
        let sentences = claim.components(separatedBy: CharacterSet(charactersIn: ".!?;:"))
        for sentence in sentences {
            let words = sentence.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "(" || $0 == ")" || $0 == "\"" })
            for (index, raw) in words.enumerated() where index > 0 {
                let word = raw.trimmingCharacters(in: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "-")))
                guard word.count >= 2, let first = word.first, first.isUppercase, word.contains(where: \.isLetter),
                      !ordinary.contains(word) else { continue }
                let lower = word.lowercased()
                // Title Case on an ordinary spoken word ("Weekly Exports") is
                // fine; only words the speakers never used are flagged.
                if !haystack.contains(lower), !spoken.contains(where: { sameWord(lower, $0) }) { unsupported.append(word) }
            }
        }
        return unsupported
    }
}

/// The rules each kind of note line has to pass beyond plain grounding.
enum MeetingNoteRules {
    /// Call apps and browsers. The meeting happens *in* them; they are never a
    /// topic, team or person unless the speakers actually talk about them.
    static let appNames = [
        "Zoom", "Google Meet", "Meet", "Microsoft Teams", "Teams", "Slack", "Huddle", "FaceTime", "Webex",
        "Discord", "Chrome", "Google Chrome", "Safari", "Arc", "Firefox", "Edge", "Brave", "Opera",
    ]

    /// App names (plus this meeting's own app) that `text` mentions but the
    /// transcript lines never do.
    static func unspokenAppNames(in text: String, lines: [MeetingGrounding.Line], sourceApp: String?) -> [String] {
        let spoken = lines.map(\.text).joined(separator: " ").lowercased()
        let names = appNames + (sourceApp.map { [$0] } ?? [])
        return names.filter { name in
            containsWord(text, name) && !containsWord(spoken, name.lowercased())
        }
    }

    /// Removes app names from a title or heading ("Chrome sync on roadmap" →
    /// "Sync on roadmap").
    static func strippingAppNames(_ text: String, sourceApp: String?) -> String {
        var result = text
        for name in (appNames + (sourceApp.map { [$0] } ?? [])).sorted(by: { $0.count > $1.count }) {
            result = result.replacingOccurrences(of: #"(?i)\b\#(NSRegularExpression.escapedPattern(for: name))\b"#, with: "", options: .regularExpression)
        }
        result = result.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—:·|,"))
        if let first = result.first, first.isLowercase { result = first.uppercased() + result.dropFirst() }
        return result
    }

    static func containsWord(_ text: String, _ word: String) -> Bool {
        text.range(of: #"(?i)\b\#(NSRegularExpression.escapedPattern(for: word))\b"#, options: .regularExpression) != nil
    }

    /// Language that shows a choice was actually settled.
    private static let decisionCue = #"\b(agree|agreed|agreement|decide|decided|decision|settled|go with|going with|went with|approved?|confirm|confirmed|chose|choose|chosen|picked?|stick with|sticking with|switch to|move forward|final|finalized|let's do|let's go|let's use|let's keep|let's move|let's make|we'll go|we will go|we'll use|we will use|we'll do|we're going to|we are going to|plan is|that works|sounds good|done deal|instead)\b"#

    /// A decision must be a statement (not a question or an open option) whose
    /// supporting lines show a choice being settled. Most of what the model
    /// files as a decision is a task, a proposal or a status update.
    static func isDecision(_ text: String, support lines: [MeetingGrounding.Line]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasSuffix("?"), !MeetingNotesCleanup.isNonDecision(trimmed) else { return false }
        let lower = trimmed.lowercased()
        let tentative = #"^(consider|explore|discuss|look into|think about|maybe|possibly|potentially)\b|\b(might|may|could|considering|exploring|thinking about)\b"#
        if lower.range(of: tentative, options: .regularExpression) != nil { return false }
        return lines.contains { line in
            line.text.lowercased().replacingOccurrences(of: "’", with: "'").range(of: decisionCue, options: .regularExpression) != nil
        }
    }

    /// A follow-up must be a specific open question: a full sentence with real
    /// content, not generic process filler or a speculative question the model
    /// made up ("how will X affect Y"), and raised as a question (or an
    /// explicit unknown) in the transcript.
    static func isOpenQuestion(_ text: String, support lines: [MeetingGrounding.Line]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let speculative = #"^(how will|how would|how might|how could|how does|what will|what would|what is the (impact|effect|outcome|purpose|goal)|what are the (impacts|effects|outcomes|risks))\b|\b(affect|impact|be managed|be handled|be ensured)\b"#
        guard trimmed.split(separator: " ").count >= 4,
              MeetingGrounding.contentWords(trimmed).count >= 2,
              !MeetingNotesCleanup.isGenericItem(trimmed),
              trimmed.lowercased().range(of: speculative, options: .regularExpression) == nil else { return false }
        let cue = #"\?|\b(not sure|unsure|don't know|do not know|unclear|figure out|find out|wondering|whether|open question|tbd|to be decided|need to check|have to check|need to confirm)\b"#
        return lines.contains { line in
            line.text.lowercased().replacingOccurrences(of: "’", with: "'").range(of: cue, options: .regularExpression) != nil
        }
    }

    /// A task needs its source lines to show someone taking it on or being
    /// asked: the model otherwise recasts status updates ("the export is
    /// slow") as work items.
    static func isTask(support lines: [MeetingGrounding.Line]) -> Bool {
        let cue = #"\b(i'll|i will|i'm going to|i am going to|i can|we'll|we will|we're going to|we are going to|going to|gonna|will|can you|could you|would you|will you|please|need to|needs to|have to|has to|should|let's|let me (?!know)|action item|follow up|take care of|look into|by (monday|tuesday|wednesday|thursday|friday|tomorrow|tonight|today|eod|end of|next))\b"#
        return lines.contains { line in
            line.text.lowercased().replacingOccurrences(of: "’", with: "'").range(of: cue, options: .regularExpression) != nil
        }
    }

    /// A key point is a short note in the third person. A long line or one
    /// in the first person ("I'll…", "my…") is the model copying the
    /// transcript, usually a garbled stretch, rather than taking a note.
    static func isNotePoint(_ text: String) -> Bool {
        guard text.split(separator: " ").count <= 28 else { return false }
        let firstPerson = #"(^|[^\w'])(i|i'm|i'll|i've|i'd|me|my|mine)([^\w']|$)"#
        return text.lowercased().replacingOccurrences(of: "’", with: "'").range(of: firstPerson, options: .regularExpression) == nil
    }

    /// The owner of a task, checked against the line that supports it. The
    /// model may only name a speaker label or someone the transcript names
    /// (anything else becomes unassigned), and the most common slip — a
    /// commitment made by one side credited to the other — is corrected from
    /// the line itself: "I'll send it" belongs to whoever said it; "can you
    /// send it" belongs to the other person when only two people are talking.
    static func owner(
        modelOwner: String?,
        supportLine: MeetingGrounding.Line?,
        speakers: [String],
        allowed: [String]
    ) -> String? {
        let unknown: Set<String> = ["", "unassigned", "unknown", "none", "n/a", "nobody", "everyone", "all", "team"]
        var owner = modelOwner?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let candidate = owner {
            let match = allowed.first { $0.caseInsensitiveCompare(candidate) == .orderedSame }
            owner = unknown.contains(candidate.lowercased()) ? nil : match
        }
        guard let line = supportLine else { return owner }
        let text = line.text.lowercased().replacingOccurrences(of: "’", with: "'")
        let commits = text.range(of: #"\b(i'll|i will|i can|i'm going to|i am going to|let me (?!know)|i'll take|i'll do|i will do|i'll handle|i can take)\b"#, options: .regularExpression) != nil
        let requests = text.range(of: #"\b(can you|could you|would you|will you|can u|please)\b"#, options: .regularExpression) != nil
        if commits, !requests { return line.speaker }
        if requests, !commits, owner == nil || owner == line.speaker {
            let others = speakers.filter { $0 != line.speaker }
            return others.count == 1 ? others[0] : nil
        }
        return owner
    }
}

/// Small text helpers shared by the notes pipeline.
enum MeetingNoteText {
    /// "04:07" or "1:02:09" → seconds.
    static func seconds(fromTimestamp stamp: String) -> TimeInterval? {
        let parts = stamp.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(separator: ":")
        let numbers = parts.compactMap { Int($0) }
        guard (2...3).contains(parts.count), numbers.count == parts.count else { return nil }
        return TimeInterval(numbers.reduce(0) { $0 * 60 + $1 })
    }

    /// Replaces whole-word, case-sensitive occurrences of a speaker label.
    static func replacingLabel(_ old: String, with new: String, in text: String) -> String {
        text.replacingOccurrences(of: #"\b\#(NSRegularExpression.escapedPattern(for: old))\b"#, with: new, options: .regularExpression)
    }
}
