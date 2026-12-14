import Foundation

// Fixes misheard vocabulary in transcribed text — and, more importantly,
// knows when not to.
//
// The terms passed in are replacement TARGETS, so they must be curated: the
// ones the user typed into their Dictionary, and the context packs active for
// the app. Words the app merely learned on its own are recogniser hints only
// and never belong here; that distinction is what every shipping dictation
// tool draws (Wispr Flow, Superwhisper, VoiceInk), and blurring it is how
// "my" became "Ma".
//
// The matcher abstains by default. A word is only ever rewritten when:
//   - it, or two/three words read together, spell a term exactly
//     ("git hub" -> "GitHub", "github" -> "GitHub", "fine tuning" -> "fine-tuning");
//   - two words join into a near-exact term ("fresh disk" -> "Freshdesk");
//   - a word the spell checker does not know sits close to a term by spelling
//     or sound ("Cagle" -> "Kaggle").
// It never touches a correctly spelled word, a contraction, anything glued to
// code-like punctuation (URLs, emails, paths, flags, identifiers), a short
// word, or a span that crosses punctuation; it never joins through a function
// word ("red is" is not "Redis"); and when two terms fit about equally well it
// leaves the text alone rather than guess.
//
// Scoring reuses the similarity and phonetic-key code in MeetingPhonetics
// (FluidAudio's length-penalised edit distance, Apache-2.0). The guards follow
// Handy's n-gram matcher (MIT) and FluidAudio's stopword and short-word rules;
// the literal-token and runner-up rules are VoiceInk's ideas (GPL),
// reimplemented.
enum TermCorrector {
    /// Minimum score for a misheard single word to become a term.
    static let fuzzyThreshold = 0.72
    /// Two words must join almost exactly into a term.
    static let compoundThreshold = 0.85
    /// A second term scoring within this of the best makes the match ambiguous.
    static let runnerUpMargin = 0.04
    /// Shorter words carry too little signal to match by similarity.
    static let minimumFuzzyLetters = 4
    /// Longest run of words read together as one term.
    static let maximumSpan = 3
    /// Endings a term may carry without being a different word.
    static let inflections = ["s", "es", "ed", "ing"]

    /// Whether "the spell checker does not know this word" says anything
    /// about mishearing. When it rejects much of a passage, the passage is in
    /// a language it was not set up for and every word would look misheard,
    /// so callers should then report all words as ordinary.
    static func spellCheckIsInformative(unknownWords: Int, totalWords: Int) -> Bool {
        guard totalWords >= 8 else { return true }
        return Double(unknownWords) / Double(totalWords) <= 0.35
    }

    /// Corrects `text`. `userTerms` are the words the user vouched for and
    /// take priority; `packTerms` are shipped vocabulary. `isOrdinary`
    /// reports whether a word, exactly as written, is one the spell checker
    /// knows — so names and everyday words are left alone.
    static func correct(
        _ text: String,
        userTerms: [String],
        packTerms: [String],
        isOrdinary: (String) -> Bool
    ) -> String {
        guard !text.isEmpty else { return text }
        let terms = Terms(userTerms: userTerms, packTerms: packTerms, isOrdinary: isOrdinary)
        guard !terms.isEmpty else { return text }
        let line = Line(text)
        guard !line.words.isEmpty else { return text }

        var output = line.separators[0]
        var index = 0
        while index < line.words.count {
            let (replacement, span) = match(at: index, in: line, terms: terms, isOrdinary: isOrdinary)
            output += replacement ?? line.text(from: index, span: span)
            output += line.separators[index + span]
            index += span
        }
        return output
    }

    /// The replacement for the words starting at `index` (nil to keep them)
    /// and how many words it covers.
    private static func match(
        at index: Int,
        in line: Line,
        terms: Terms,
        isOrdinary: (String) -> Bool
    ) -> (replacement: String?, span: Int) {
        guard !line.isLiteral(index) else { return (nil, 1) }
        let word = line.words[index]

        // Several words that spell one term when read together.
        for span in stride(from: maximumSpan, through: 2, by: -1) where line.canJoin(from: index, span: span) {
            let parts = line.words[index..<(index + span)]
            let joined = parts.map { $0.lowercased() }.joined()
            let original = line.text(from: index, span: span)
            if let term = terms.exact[joined] {
                // Same words, different casing or hyphenation: always safe.
                // Fewer words than were spoken is a join, which a function
                // word must never be part of.
                guard term.wordCount == span || !parts.contains(where: isFunctionWord) else { continue }
                let replacement = MeetingPhoneticCorrector.cased(term.core, like: word)
                return (replacement == original ? nil : replacement, span)
            }
            if !parts.contains(where: isFunctionWord), let (term, ending) = terms.inflected(joined), term.wordCount == 1 {
                return (MeetingPhoneticCorrector.cased(term.core, like: word) + ending, span)
            }
        }

        // The word itself is a term, perhaps in the wrong case.
        let key = word.lowercased()
        if let term = terms.exact[key] {
            let hasOwnCasing = term.core != term.core.lowercased()
            guard hasOwnCasing, term.core != word, !isOrdinary(word) else { return (nil, 1) }
            return (term.core, 1)
        }
        // "benchmarks" is the term "benchmark", not a mishearing of it.
        if terms.inflected(key) != nil { return (nil, 1) }

        // Two words that join into a near-exact term.
        if line.canJoin(from: index, span: 2) {
            let parts = line.words[index..<(index + 2)]
            let joined = parts.map { $0.lowercased() }.joined()
            let eitherIsATerm = parts.contains { terms.exact[$0.lowercased()] != nil }
            if joined.count >= 6, !eitherIsATerm, !parts.contains(where: isFunctionWord),
               parts.allSatisfy({ $0.count >= 2 }),
               let term = terms.best(for: joined, as: .joinedPair) {
                return (MeetingPhoneticCorrector.cased(term.core, like: word), 2)
            }
        }

        // A word the spell checker does not know, close to a term.
        guard word.count >= minimumFuzzyLetters, !isOrdinary(word),
              let term = terms.best(for: key, as: .word) else { return (nil, 1) }
        return (MeetingPhoneticCorrector.cased(term.core, like: word), 1)
    }

    private static func isFunctionWord(_ word: String) -> Bool {
        functionWords.contains(word.lowercased())
    }

    /// Words that hold a sentence together. They are never part of a join:
    /// "a sync" is not "async", "do I" is not "DOI", "stand up" is not
    /// "standup".
    private static let functionWords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "there", "here",
        "i", "me", "my", "we", "us", "our", "you", "your", "he", "him", "his", "she", "her",
        "it", "its", "they", "them", "their", "who", "whom", "whose", "which", "what",
        "am", "is", "are", "was", "were", "be", "been", "being", "do", "does", "did",
        "have", "has", "had", "can", "could", "will", "would", "shall", "should", "may", "might", "must",
        "and", "or", "but", "nor", "so", "yet", "if", "then", "than", "because", "while", "when", "where", "why", "how",
        "to", "of", "in", "on", "at", "by", "for", "from", "with", "as", "into", "onto", "about",
        "up", "down", "out", "off", "over", "under", "through", "after", "before", "between",
        "not", "no", "yes", "too", "very", "just", "also", "only", "now", "well", "all", "any", "some", "each", "both",
    ]

    // MARK: - Vocabulary

    private struct Term {
        /// The term as it should be written, without trailing punctuation.
        let core: String
        /// Lowercased letters and digits: what it is matched on.
        let key: String
        let keyCount: Int
        let wordCount: Int
        /// Phonetic key. Its first sound must agree with the heard word's, so
        /// "Cagle" can reach "Kaggle" but "bound" cannot reach "inbound".
        let sound: String
        /// A shipped term that is a single everyday word ("dataset",
        /// "ledger"). The recogniser already knows these, so had one been
        /// said it would be in the text: they are matched exactly but never
        /// guessed at. The user's own terms are exempt — people teach macOS
        /// their name and then add it here because it keeps being misheard.
        let isEverydayWord: Bool
    }

    private enum Probe {
        /// One word the spell checker does not know.
        case word
        /// Two ordinary words read as one.
        case joinedPair
    }

    private struct Terms {
        let all: [Term]
        let exact: [String: Term]
        var isEmpty: Bool { all.isEmpty }

        init(userTerms: [String], packTerms: [String], isOrdinary: (String) -> Bool) {
            var all: [Term] = []
            var exact: [String: Term] = [:]
            let vocabulary = userTerms.map { ($0, true) } + packTerms.map { ($0, false) }
            for (written, isUserTerm) in vocabulary {
                let core = written.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                let words = core.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                let key = words.joined().lowercased()
                // Earlier entries win, so the user's spelling beats a pack's.
                guard key.count >= 2, exact[key] == nil else { continue }
                let term = Term(core: core, key: key, keyCount: key.count, wordCount: words.count,
                                sound: PhoneticKey.key(key),
                                isEverydayWord: !isUserTerm && words.count == 1 && isOrdinary(core))
                all.append(term)
                exact[key] = term
            }
            self.all = all
            self.exact = exact
        }

        /// `joined` as a term plus an ending ("checkpoints" -> checkpoint + s).
        func inflected(_ joined: String) -> (term: Term, ending: String)? {
            for ending in TermCorrector.inflections where joined.hasSuffix(ending) {
                let base = String(joined.dropLast(ending.count))
                if base.count >= 5, let term = exact[base] { return (term, ending) }
            }
            return nil
        }

        /// The single clearly best term for `probe`, or nil when nothing is
        /// close enough or two different terms are about equally close.
        func best(for probe: String, as kind: Probe) -> Term? {
            let probeCount = probe.count
            let probeSound = PhoneticKey.key(probe)
            var best: (term: Term, score: Double)?
            var runnerUp = 0.0
            for term in all where term.keyCount >= TermCorrector.minimumFuzzyLetters && !term.isEverydayWord {
                let ratio = Double(Swift.min(probeCount, term.keyCount)) / Double(Swift.max(probeCount, term.keyCount))
                guard ratio >= 0.6, term.sound.first == probeSound.first else { continue }
                let soundsAlike = !probeSound.isEmpty && probeSound == term.sound
                var score = TextSimilarity.lengthPenalized(probe, term.key)
                switch kind {
                case .word:
                    guard term.wordCount == 1 else { continue }
                    // A sound-alike is credited even when the spelling is
                    // further off ("Cagle" / "Kaggle").
                    if soundsAlike, score >= MeetingPhoneticCorrector.phoneticMinOrthographic {
                        score = Swift.max(score, MeetingPhoneticCorrector.phoneticFloor)
                    }
                case .joinedPair:
                    // Two real words must both look and sound like the term:
                    // "local cost" is one letter from "localhost" and is not it.
                    guard soundsAlike else { continue }
                }
                if score > (best?.score ?? 0) {
                    runnerUp = best?.score ?? 0
                    best = (term, score)
                } else if score > runnerUp {
                    runnerUp = score
                }
            }
            let threshold = kind == .word ? TermCorrector.fuzzyThreshold : TermCorrector.compoundThreshold
            guard let best, best.score >= threshold, best.score - runnerUp >= TermCorrector.runnerUpMargin else {
                return nil
            }
            return best.term
        }
    }

    // MARK: - Text

    /// The text as words and the separators around them, so it can be rebuilt
    /// exactly: `separators[i]` precedes `words[i]`, and the last separator
    /// trails the last word.
    private struct Line {
        private(set) var words: [String] = []
        private(set) var separators: [String] = [""]

        init(_ text: String) {
            for character in text {
                if character.isLetter || character.isNumber {
                    if words.count < separators.count { words.append("") }
                    words[words.count - 1].append(character)
                } else {
                    if separators.count == words.count { separators.append("") }
                    separators[separators.count - 1].append(character)
                }
            }
            if separators.count == words.count { separators.append("") }
        }

        /// The original text of `span` words from `index`, inner separators included.
        func text(from index: Int, span: Int) -> String {
            var result = words[index]
            for offset in 1..<span {
                result += separators[index + offset] + words[index + offset]
            }
            return result
        }

        /// Whether `span` words from `index` are plain prose separated only by
        /// spaces — never across punctuation or a line break.
        func canJoin(from index: Int, span: Int) -> Bool {
            guard index + span <= words.count else { return false }
            for offset in 0..<span where isLiteral(index + offset) { return false }
            for offset in 1..<span where !separators[index + offset].allSatisfy({ $0 == " " || $0 == "\t" }) {
                return false
            }
            return true
        }

        /// Punctuation that marks a token as code, an address or a path when
        /// it touches a word.
        private static let binding: Set<Character> = ["@", "#", "$", "\\", "/", "_", "=", "<", ">", "*", "%", "|", "^", "~", "&", "+", "`"]

        /// A word that must be passed through untouched: it holds a digit, is
        /// glued to its neighbour ("don't", "example.com", "user_id"), or
        /// touches code-like punctuation ("--flag", ".env", "#channel").
        func isLiteral(_ index: Int) -> Bool {
            let word = words[index]
            if word.contains(where: \.isNumber) { return true }
            let before = separators[index]
            let after = separators[index + 1]
            if index > 0, !before.isEmpty, !before.contains(where: \.isWhitespace) { return true }
            if index + 1 < words.count, !after.isEmpty, !after.contains(where: \.isWhitespace),
               !isPossessive(index) {
                return true
            }
            if let last = before.last, Self.binding.contains(last) || last == "-" || last == "." { return true }
            if let first = after.first, Self.binding.contains(first) { return true }
            return false
        }

        /// "Kubernetes's": the apostrophe-s belongs to the word, it does not
        /// make it a contraction.
        private func isPossessive(_ index: Int) -> Bool {
            let after = separators[index + 1]
            guard after == "'" || after == "’", words[index + 1].lowercased() == "s" else { return false }
            return separators[index + 2].first.map { !$0.isLetter && !$0.isNumber } ?? true
        }
    }
}
