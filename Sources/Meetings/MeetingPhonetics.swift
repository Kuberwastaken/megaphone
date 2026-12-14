import Foundation

// Shared pieces for matching misheard words to vocabulary: a length-penalised
// edit distance (FluidAudio's VocabularyRescorer, Apache-2.0) and a coarse
// phonetic key, used by `TermCorrector`; the extraction of distinctive terms
// from a transcript; and `MeetingTermCorrector`, which runs `TermCorrector`
// over a meeting's lines. Everything here is pure and unit-tested; the
// dictionary check (what counts as an ordinary word) is injected so nothing
// has a system dependency.

enum TextSimilarity {
    /// Classic Levenshtein edit distance.
    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = Swift.min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    /// 1 − dist/maxLen over lowercased letter-only forms (0…1).
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a.lowercased()), y = Array(b.lowercased())
        let maxLen = Swift.max(x.count, y.count)
        guard maxLen > 0 else { return 1 }
        return 1 - Double(levenshtein(x, y)) / Double(maxLen)
    }

    /// Similarity scaled by √(shorter/longer), so a short query doesn't score
    /// high against a much longer term (FluidAudio's lengthPenalizedSimilarity).
    static func lengthPenalized(_ a: String, _ b: String) -> Double {
        let la = a.count, lb = b.count
        guard la > 0, lb > 0 else { return 0 }
        let ratio = Double(Swift.min(la, lb)) / Double(Swift.max(la, lb))
        return similarity(a, b) * ratio.squareRoot()
    }
}

/// A compact Metaphone-style consonant skeleton: enough to group acoustic
/// look-alikes, not a full Double Metaphone. Used only as a secondary signal
/// alongside edit distance, so its coarseness is tolerable.
enum PhoneticKey {
    static func key(_ raw: String) -> String {
        let lower = raw.lowercased().unicodeScalars.filter { CharacterSet.lowercaseLetters.contains($0) }
        var s = String(String.UnicodeScalarView(lower))
        guard !s.isEmpty else { return "" }
        // Digraphs first.
        let digraphs: [(String, String)] = [
            ("sch", "sk"), ("tch", "x"), ("ph", "f"), ("gh", "f"), ("ck", "k"), ("sh", "x"),
            ("ch", "x"), ("th", "0"), ("qu", "k"), ("wr", "r"), ("kn", "n"), ("wh", "w"), ("dg", "j"),
        ]
        for (from, to) in digraphs { s = s.replacingOccurrences(of: from, with: to) }
        var out = ""
        let chars = Array(s)
        for (i, c) in chars.enumerated() {
            let mapped: Character?
            switch c {
            case "a", "e", "i", "o", "u", "y":
                mapped = i == 0 ? c : nil        // keep only a leading vowel
            case "c":
                let next = i + 1 < chars.count ? chars[i + 1] : " "
                mapped = "eiy".contains(next) ? "s" : "k"
            case "q": mapped = "k"
            case "x": mapped = "k"
            case "z": mapped = "s"
            case "v": mapped = "f"
            case "w": mapped = i == 0 ? "w" : nil
            case "h": mapped = i == 0 ? "h" : nil
            default: mapped = c
            }
            if let m = mapped, out.last != m { out.append(m) }   // collapse runs
        }
        return out
    }

    static func matches(_ a: String, _ b: String) -> Bool {
        let ka = key(a), kb = key(b)
        return !ka.isEmpty && ka == kb
    }
}

/// Pulls the distinctive terms out of a transcript — the words worth treating
/// as vocabulary: inner-caps ("Freshdesk"), all-caps acronyms ("MCP", "JSON"),
/// and capitalized words a dictionary doesn't know (names, products). Ordinary
/// words are left out so they can't become correction targets.
enum MeetingTerms {
    static func distinctive(in text: String, isOrdinary: (String) -> Bool) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        for token in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." }) {
            let word = token.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard word.count >= 2, word.count <= 40, word.contains(where: \.isLetter) else { continue }
            let key = word.lowercased()
            guard !seen.contains(key) else { continue }
            if isDistinctive(word, isOrdinary: isOrdinary) {
                seen.insert(key)
                terms.append(word)
            }
        }
        return terms
    }

    static func isDistinctive(_ word: String, isOrdinary: (String) -> Bool) -> Bool {
        let letters = word.filter(\.isLetter)
        guard !letters.isEmpty else { return false }
        // ALL-CAPS acronym (MCP, API, JSON), length 2-6.
        if letters.count >= 2, letters.count <= 6, letters.allSatisfy({ $0.isUppercase }) { return true }
        // Inner capital after the first letter (Freshdesk, GitHub, PostgreSQL).
        let inner = word.dropFirst()
        if inner.contains(where: \.isUppercase) { return true }
        // Contains a digit (k8s, s3, v2).
        if word.contains(where: \.isNumber) { return true }
        // Capitalized word the dictionary doesn't know (a name or product).
        if let first = word.first, first.isUppercase, !isOrdinary(word.lowercased()) { return true }
        return false
    }
}

/// Fixes misheard names and terms in a meeting transcript with
/// `TermCorrector`, the same conservative matcher dictation uses: it never
/// changes a correctly spelled word, a contraction, or anything across
/// punctuation.
///
/// The replacement targets are curated, never harvested from the transcript.
/// A term picked up from what was said would let a word from one part of
/// the call rewrite words in another, and a misheard word harvested as a
/// "term" would be protected from its own fix.
enum MeetingTermCorrector {
    /// The words the user vouched for: the attendees' names (full and first
    /// name; an email address gives only the name before the "@") and the
    /// terms they typed into their Dictionary.
    static func userTerms(attendees: [String], dictionaryTerms: [String]) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        func add(_ term: String) {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { return }
            terms.append(trimmed)
        }
        for attendee in attendees {
            let trimmed = attendee.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.contains("@") { add(trimmed) }
            add(MeetingPerson.shortName(trimmed))
        }
        dictionaryTerms.forEach(add)
        return terms
    }

    /// Corrects each line on its own. `packTerms` are the shipped glossary and
    /// context-pack terms. `isOrdinary` reports whether the spell checker
    /// knows a word of the transcript exactly as written; `isEverydayTerm`
    /// answers the same for a pack term (see `TermCorrector.correct`).
    static func correct(
        _ segments: [MeetingSegment],
        userTerms: [String],
        packTerms: [String],
        isOrdinary: (String) -> Bool,
        isEverydayTerm: (String) -> Bool
    ) -> [MeetingSegment] {
        guard !userTerms.isEmpty || !packTerms.isEmpty else { return segments }
        return segments.map {
            var segment = $0
            segment.text = TermCorrector.correct(
                segment.text,
                userTerms: userTerms,
                packTerms: packTerms,
                isOrdinary: isOrdinary,
                isEverydayTerm: isEverydayTerm
            )
            return segment
        }
    }
}
