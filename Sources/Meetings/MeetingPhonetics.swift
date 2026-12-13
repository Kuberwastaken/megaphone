import Foundation

// Fuzzy, phonetic transcript correction against a meeting's live vocabulary —
// the general form of "cash → cache". Instead of a hand-written homophone map,
// a misheard term is matched to the right word by SOUND and SPELLING against
// the names, glossary, and distinctive terms that actually belong to this
// meeting. So "fresh disk" → "Freshdesk" fires with no rule, while a finance
// call's "cash" is never touched because "cache" isn't in its vocabulary.
//
// Approach follows the shipping SOTA (FluidAudio's VocabularyRescorer, Apache):
// normalized/length-penalized edit distance is the primary signal, with a
// lightweight phonetic key as a secondary so acoustic look-alikes that edit
// distance misses ("sequel"/"SQL") still group. Everything here is pure and
// unit-tested; the dictionary check (what counts as an ordinary word) is
// injected so the matcher has no system dependency.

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

enum MeetingPhoneticCorrector {
    /// Minimum combined score to replace a non-ordinary word.
    static let baseThreshold = 0.62
    /// An ordinary dictionary word is only replaced on a near-identical
    /// spelling — high enough that a single edit on a short/medium word
    /// ("would"/"could") stays put and a mere sound-alike ("my"/"Ma",
    /// "use"/"USA") never crosses.
    static let closeSpelling = 0.90
    /// A multi-word span (compound) is riskier — it can swallow a stray leading
    /// word — so it must join almost exactly (FluidAudio's stopword-span bar).
    static let spanBar = 0.85
    /// Score credited when the phonetic keys match (a sound-alike).
    static let phoneticFloor = 0.80
    /// A phonetic match still needs at least this much spelling overlap, to
    /// stop the coarse key from pairing unrelated words.
    static let phoneticMinOrthographic = 0.45

    struct Match { let term: String; let score: Double; let span: Int }

    /// Best vocabulary match for `probe` (a single word or a joined compound).
    /// `creditPhonetic` disables the sound-alike boost for callers that must
    /// decide on spelling alone (a correctly spelled everyday word).
    static func bestMatch(for probe: String, span: Int, vocabulary: [String], creditPhonetic: Bool = true) -> Match? {
        var best: Match?
        for term in vocabulary {
            let termKey = term.filter { $0.isLetter || $0.isNumber }
            guard !termKey.isEmpty else { continue }
            let orthographic = TextSimilarity.lengthPenalized(probe, termKey)
            var score = orthographic
            if creditPhonetic, orthographic >= phoneticMinOrthographic, PhoneticKey.matches(probe, termKey) {
                score = Swift.max(score, phoneticFloor)
            }
            if score > (best?.score ?? 0) { best = Match(term: term, score: score, span: span) }
        }
        return best
    }

    /// Corrects a line of text against the meeting vocabulary. `isOrdinary`
    /// reports whether a lowercased word is a known dictionary word (so common
    /// words are only replaced on a near-identical spelling). Replacements are
    /// longest-span-first and never cascade (an inserted term isn't re-matched).
    static func correct(_ text: String, vocabulary: [String], isOrdinary: (String) -> Bool) -> String {
        guard !vocabulary.isEmpty else { return text }
        let tokens = tokenize(text)
        guard !tokens.isEmpty else { return text }
        var output = ""
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            guard token.isWord else { output += token.text; i += 1; continue }

            var applied = false
            // Try a two-word compound first ("fresh disk" -> "Freshdesk"), then
            // the single word.
            for span in [2, 1] where i + span <= tokens.count {
                let wordTokens = tokens[i..<(i + span)].filter(\.isWord)
                guard wordTokens.count == span else { continue }
                let probe = wordTokens.map { $0.letters }.joined()
                guard probe.count >= 2 else { continue }
                // A single, correctly spelled everyday word is only ever
                // replaced on a near-identical spelling, never on a sound-alike,
                // so learned vocabulary ("Ma", "USA", "Could") can't hijack
                // "my", "use", "would" when dictating anywhere.
                let singleOrdinary = span == 1 && isOrdinary(wordTokens[0].letters.lowercased())
                guard let match = bestMatch(for: probe, span: span, vocabulary: vocabulary,
                                            creditPhonetic: !singleOrdinary) else { continue }
                // Already the right word? leave it.
                if probe.lowercased() == match.term.filter({ $0.isLetter || $0.isNumber }).lowercased() { continue }
                let bar: Double = span >= 2
                    ? spanBar
                    : (singleOrdinary ? closeSpelling : baseThreshold)
                guard match.score >= bar else { continue }
                output += cased(match.term, like: wordTokens[0].text)
                // Preserve the trailing separator of the span's last token.
                output += tokens[i + span - 1].trailing
                i += span
                applied = true
                break
            }
            if !applied { output += token.text; i += 1 }
        }
        return output
    }

    // MARK: Tokenizing

    struct Token { let text: String; let letters: String; let trailing: String; var isWord: Bool { !letters.isEmpty } }

    /// Splits into word tokens (letters/digits, keeping a leading/trailing
    /// apostrophe out) each carrying its trailing whitespace/punctuation, so
    /// the text can be rebuilt exactly.
    static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if chars[i].isLetter || chars[i].isNumber {
                var word = ""
                while i < chars.count, chars[i].isLetter || chars[i].isNumber { word.append(chars[i]); i += 1 }
                var trailing = ""
                while i < chars.count, !(chars[i].isLetter || chars[i].isNumber) { trailing.append(chars[i]); i += 1 }
                tokens.append(Token(text: word + trailing, letters: word, trailing: trailing))
            } else {
                var sep = ""
                while i < chars.count, !(chars[i].isLetter || chars[i].isNumber) { sep.append(chars[i]); i += 1 }
                tokens.append(Token(text: sep, letters: "", trailing: sep))
            }
        }
        return tokens
    }

    /// Matches the replacement's case to the original word: an ALL-CAPS or
    /// Capitalized source lifts a lowercase term; an already-cased term
    /// (Freshdesk, JSON) is left as written.
    static func cased(_ term: String, like original: String) -> String {
        let hasOwnCase = term.dropFirst().contains(where: \.isUppercase)
        if hasOwnCase { return term }
        if original.allSatisfy({ !$0.isLetter || $0.isUppercase }), original.contains(where: \.isUppercase) {
            return term.uppercased()
        }
        if let first = original.first, first.isUppercase { return term.prefix(1).uppercased() + term.dropFirst() }
        return term
    }
}
