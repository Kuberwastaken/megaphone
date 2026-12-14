import Foundation

/// Splits a dictation that is still being spoken into pieces Smart cleanup
/// can work on before the user lets go of the hotkey.
///
/// The recogniser delivers finalized text progressively; this accumulates it
/// and hands out chunks cut only at sentence ends, so each chunk reads as
/// whole sentences to the model. It is deliberately conservative about what
/// counts as a sentence end — a missed boundary only makes a chunk longer,
/// while a false one would split a number, a URL or a pause the cleanup pass
/// rejoins.
///
/// The newest complete sentence and anything after it are never handed out:
/// the end of a dictation can turn out to be a spoken command ("press
/// enter", "scratch that"), and it is where the speaker is most likely to
/// correct themselves.
struct SmartCleanupChunker {
    /// Smaller pieces are mostly model start-up cost and lose context.
    static let shortestChunk = 250
    /// About a second and a half for the on-device model when warm.
    static let longestChunk = 500
    /// A run of short sentences followed by one longer than this is handed
    /// out before the long one rather than glued to it.
    static let longestRunBeforeLongSentence = 1_000

    /// Everything handed out so far, exactly as received.
    private(set) var handedOut = ""
    /// Everything received and not yet handed out.
    private(set) var pending = ""

    mutating func append(_ text: String) {
        pending += text
    }

    /// The next chunk worth cleaning on its own, or nil when there is not yet
    /// enough complete text that can safely leave the hold-back.
    mutating func nextChunk() -> String? {
        let ends = Self.sentenceEnds(in: pending)
        // The last sentence end closes the newest complete sentence, which
        // stays behind with whatever follows it.
        let eligible = ends.dropLast().map { (index: $0, length: pending.distance(from: pending.startIndex, to: $0)) }
        let cut: String.Index
        if let best = eligible.last(where: { (Self.shortestChunk...Self.longestChunk).contains($0.length) }) {
            cut = best.index
        } else if let firstLong = eligible.first(where: { $0.length > Self.longestChunk }) {
            // Never split a sentence: one that crosses the window goes out
            // whole, unless short sentences before it can go out first.
            if firstLong.length > Self.longestRunBeforeLongSentence,
               let shorter = eligible.last(where: { $0.length < Self.shortestChunk }) {
                cut = shorter.index
            } else {
                cut = firstLong.index
            }
        } else {
            return nil
        }
        let chunk = String(pending[..<cut])
        pending = String(pending[cut...])
        handedOut += chunk
        return chunk
    }

    /// What remains of `finalTranscript` after everything handed out, or nil
    /// when the handed-out text is not an exact prefix of it.
    func remainingTail(of finalTranscript: String) -> String? {
        StreamedCleanupAssembly.remainingTail(of: finalTranscript, afterStreamed: [handedOut])
    }

    // MARK: - Sentence ends

    /// Words that are abbreviations when followed by a period.
    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "inc",
        "ltd", "co", "corp", "no", "approx", "fig", "mt", "ave", "dept", "est",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct",
        "nov", "dec", "mon", "tue", "wed", "thu", "fri", "sat", "sun"
    ]

    /// Words that almost never begin a written sentence: a period before one
    /// of them is a pause the recogniser mistook for a sentence end, and the
    /// minimal-punctuation pass rejoins it — so the two halves must stay in
    /// one chunk.
    private static let continuationWords: Set<String> = [
        "and", "or", "nor", "because", "to", "is", "are", "was", "were", "of",
        "than", "which", "whereas", "into", "onto"
    ]

    private static let terminators: Set<Character> = [".", "!", "?"]
    private static let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]"]

    /// Indices just past each sentence end in `text` — after the terminator
    /// and any closing quote or bracket — where whitespace or the end of the
    /// text follows. Text up to such an index is a run of whole sentences.
    static func sentenceEnds(in text: String) -> [String.Index] {
        var ends: [String.Index] = []
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            guard terminators.contains(character) else {
                index = text.index(after: index)
                continue
            }
            var end = text.index(after: index)
            while end < text.endIndex, closers.contains(text[end]) {
                end = text.index(after: end)
            }
            if end == text.endIndex || text[end].isWhitespace,
               isSentenceEnd(terminatorAt: index, endingAt: end, in: text) {
                ends.append(end)
            }
            index = end
        }
        return ends
    }

    private static func isSentenceEnd(terminatorAt terminator: String.Index, endingAt end: String.Index, in text: String) -> Bool {
        let terminatorCharacter = text[terminator]
        // An ellipsis is a pause, not a sentence end.
        if terminatorCharacter == ".", terminator > text.startIndex, text[text.index(before: terminator)] == "." {
            return false
        }
        // The whitespace-delimited token the terminator ends.
        var tokenStart = terminator
        while tokenStart > text.startIndex, !text[text.index(before: tokenStart)].isWhitespace {
            tokenStart = text.index(before: tokenStart)
        }
        let word = text[tokenStart..<terminator].drop(while: { "\"'“‘([".contains($0) })
        if terminatorCharacter == "." {
            if word.isEmpty { return false }
            // Abbreviations with inner periods (e.g., U.S., a.m.), decimal
            // versions, URLs, paths and addresses: never cut right after one.
            if word.contains(where: { ".…/@\\".contains($0) }) { return false }
            if abbreviations.contains(word.lowercased()) { return false }
            // An initial ("J. Doe").
            if word.count == 1, word.first?.isLetter == true { return false }
        }
        if word.contains("…") { return false }
        // The next word must look like the start of a sentence.
        let following = text[end...].drop(while: \.isWhitespace)
        guard let next = following.first else { return true }
        if next.isLowercase { return false }
        let nextWord = following.prefix(while: { $0.isLetter }).lowercased()
        if continuationWords.contains(nextWord) { return false }
        // A sentence that corrects the one before it ("Scratch that.",
        // "No actually, Wednesday.") must reach the model together with it.
        let opening = following.prefix(24).lowercased()
            .split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" })
            .prefix(2).joined(separator: " ")
        if correctionOpeners.contains(where: { opening == $0 || opening.hasPrefix($0 + " ") }) { return false }
        return true
    }

    /// Openings of a sentence that revises the previous one.
    private static let correctionOpeners = [
        "scratch that", "scratch this", "delete that", "delete this", "no actually",
        "no wait", "actually", "sorry", "i mean", "i meant", "wait", "correction",
        "or rather", "rather", "make that", "change that"
    ]
}

/// Puts streamed Smart cleanup back together on release.
enum StreamedCleanupAssembly {
    /// What remains of `transcript` after the text in `streamed` (joined in
    /// order), or nil when that text is not an exact prefix of the transcript
    /// ignoring whitespace differences — in which case the streamed work must
    /// be discarded. The prefix must also end at a word boundary, so a tail
    /// never starts inside a word.
    static func remainingTail(of transcript: String, afterStreamed streamed: [String]) -> String? {
        var position = transcript.startIndex
        for piece in streamed {
            for character in piece where !character.isWhitespace {
                while position < transcript.endIndex, transcript[position].isWhitespace {
                    position = transcript.index(after: position)
                }
                guard position < transcript.endIndex, transcript[position] == character else { return nil }
                position = transcript.index(after: position)
            }
        }
        guard position == transcript.startIndex || position == transcript.endIndex
                || transcript[position].isWhitespace else { return nil }
        return transcript[position...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The pasted text: each model-cleaned part gets `enforcing` (the user's
    /// corrections and punctuation preferences, which the model treats as
    /// hints) and then all parts are joined. A part that fell back to basic
    /// cleanup already had them applied and is left alone — applying
    /// corrections twice changes text that chains or swaps words.
    static func assemble(_ parts: [(text: String, cleanedByModel: Bool)], enforcing: (String) -> String) -> String {
        join(parts.map { $0.cleanedByModel ? enforcing($0.text) : $0.text })
    }

    /// Joins cleaned parts in order with single spaces, dropping empty parts.
    /// A list the model formatted keeps its lines: prose after it starts a
    /// new paragraph, and a list that starts a part starts on its own line.
    static func join(_ parts: [String]) -> String {
        var result = ""
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
                continue
            }
            let previousLine = result.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let nextLine = trimmed.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let separator: String
            switch (isListLine(previousLine), isListLine(nextLine)) {
            case (true, false):
                // A blank line, or Markdown reads the prose as a continuation
                // of the last list item.
                separator = "\n\n"
            case (_, true):
                separator = "\n"
            case (false, false):
                separator = " "
            }
            result += separator + trimmed
        }
        return result
    }

    private static func isListLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if ["- ", "* ", "• "].contains(where: { trimmed.hasPrefix($0) }) { return true }
        return trimmed.range(of: #"^\d{1,3}[.)] "#, options: .regularExpression) != nil
    }
}

/// What streamed Smart cleanup did for one dictation, for the Run Log.
struct StreamedCleanupSummary: Equatable {
    enum Tail: Equatable {
        /// Nothing was left to clean on release.
        case empty
        case cleanedByModel
        case basic
    }

    let partsCleanedByModel: Int
    let partsTotal: Int
    let tail: Tail
    let releaseSeconds: TimeInterval

    var statusMessage: String {
        let timing = String(format: "%.2fs on release", releaseSeconds)
        if partsCleanedByModel == partsTotal, tail != .basic {
            let parts = partsTotal == 1 ? "1 part" : "\(partsTotal) parts"
            return "Smart on-device cleanup succeeded (\(parts) cleaned while speaking, \(timing))"
        }
        let ending: String
        switch tail {
        case .empty: ending = "none"
        case .cleanedByModel: ending = "smart"
        case .basic: ending = "basic"
        }
        return "Smart on-device cleanup partly used basic cleanup (\(partsCleanedByModel) of \(partsTotal) parts cleaned while speaking, ending: \(ending), \(timing))"
    }
}
