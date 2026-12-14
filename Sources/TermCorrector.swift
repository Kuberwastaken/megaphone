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
// The matcher abstains by default. Text is only ever rewritten when:
//   - it, or two/three words read together, spell a distinctive term exactly
//     ("git hub" -> "GitHub", "github" -> "GitHub", "fine tuning" -> "fine-tuning");
//   - two words, one of them not a real word, both look and sound like a
//     term ("cuber netes" -> "Kubernetes");
//   - a word the spell checker does not know sounds the same as a term and
//     is spelled close to it ("Cagle" -> "Kaggle").
// A term the user added is trusted further than shipped vocabulary: two real
// words may join into it ("fresh disk" -> "Freshdesk").
//
// It never touches a correctly spelled word, a contraction, anything glued to
// code-like punctuation (URLs, emails, paths, flags, identifiers), a short
// word, a word mixing scripts, or a span that crosses punctuation. It never
// joins through a function word ("red is" is not "Redis") or into an everyday
// word ("data sets the tone" is not about datasets); a name one letter away
// from a term but sounding different is a different name ("Mehra" is not
// "Mehta"); and when two terms fit about equally well it leaves the text
// alone rather than guess.
//
// Scoring reuses the similarity and phonetic-key code in MeetingPhonetics
// (FluidAudio's length-penalised edit distance, Apache-2.0). The guards follow
// Handy's n-gram matcher (MIT) and FluidAudio's stopword and short-word rules;
// the literal-token and runner-up rules are VoiceInk's ideas (GPL),
// reimplemented.
enum TermCorrector {
    /// A misheard word must sound the same as the term and be spelled at
    /// least this close to it.
    static let wordThreshold = 0.6
    /// Two words must sound the same as the term and join almost exactly.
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

    /// The words a spell checker does not know, given the ranges it flagged.
    /// A flagged range of one token is taken at its word. A range holding
    /// several words means the checker could not identify the language of a
    /// short text and flagged the phrase whole, which says nothing about each
    /// word — so those are asked about one at a time through `isKnown`.
    static func unknownWords(inFlagged ranges: [String], isKnown: (String) -> Bool) -> Set<String> {
        var unknown = Set<String>()
        for range in ranges {
            let isPhrase = range.contains(where: \.isWhitespace)
            for word in range.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) {
                if !isPhrase || !isKnown(word) { unknown.insert(word) }
            }
        }
        return unknown
    }

    /// Corrects `text`. `userTerms` are the words the user vouched for and
    /// take priority; `packTerms` are shipped vocabulary. `isOrdinary`
    /// reports whether a word of the text, exactly as written, is one the
    /// spell checker knows — so names and everyday words are left alone.
    /// `isEverydayTerm` answers the same question for a pack term, and is
    /// kept separate so a verdict about vocabulary never leaks onto the text.
    static func correct(
        _ text: String,
        userTerms: [String],
        packTerms: [String],
        isOrdinary: (String) -> Bool,
        isEverydayTerm: (String) -> Bool
    ) -> String {
        guard !text.isEmpty else { return text }
        let terms = Terms(userTerms: userTerms, packTerms: packTerms, isEverydayTerm: isEverydayTerm)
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
                if term.wordCount == span {
                    // The same words with different casing or hyphenation.
                    // A lowercase term says nothing about how to capitalise.
                    if !term.hasOwnCasing, original.lowercased() == term.core.lowercased() { return (nil, span) }
                    let replacement = cased(term.core, like: word)
                    return (replacement == original ? nil : replacement, span)
                }
                // Fewer words than were spoken: a join.
                guard term.isJoinTarget, !parts.contains(where: isFunctionWord) else { continue }
                return (cased(term.core, like: word), span)
            }
            // "check points" -> "checkpoints", but never "dataset Ed" -> "dataseted".
            if let (term, ending) = terms.inflected(joined), term.wordCount == 1, term.isJoinTarget,
               !parts.contains(where: isFunctionWord), parts[parts.endIndex - 1].count > ending.count {
                return (cased(term.core, like: word) + ending, span)
            }
        }

        // The word itself is a term, perhaps in the wrong case.
        let key = word.lowercased()
        if let term = terms.exact[key] {
            guard term.hasOwnCasing, term.core != word, !isOrdinary(word) else { return (nil, 1) }
            return (term.core, 1)
        }
        // "benchmarks" is the term "benchmark", not a mishearing of it.
        if terms.inflected(key) != nil { return (nil, 1) }

        // Two words that both look and sound like one term.
        if line.canJoin(from: index, span: 2) {
            let parts = line.words[index..<(index + 2)]
            let joined = parts.map { $0.lowercased() }.joined()
            let eitherIsATerm = parts.contains { terms.exact[$0.lowercased()] != nil }
            if joined.count >= 6, !eitherIsATerm, !parts.contains(where: isFunctionWord),
               parts.allSatisfy({ $0.count >= 2 }) {
                // Two real words are most likely what was said; only a term
                // the user added themselves outweighs that.
                let bothAreRealWords = parts.allSatisfy(isOrdinary)
                if let term = terms.best(for: joined, as: .joinedPair, userTermsOnly: bothAreRealWords) {
                    return (cased(term.core, like: word), 2)
                }
            }
        }

        // A word the spell checker does not know, close to a term.
        guard word.count >= minimumFuzzyLetters, !isOrdinary(word),
              let term = terms.best(for: key, as: .word, userTermsOnly: false) else { return (nil, 1) }
        return (cased(term.core, like: word), 1)
    }

    /// Matches the term's case to the word it replaces. A term with any
    /// capital of its own is written as it is; a lowercase term follows the
    /// text — shouted if the text is, capitalised if the word was.
    private static func cased(_ term: String, like word: String) -> String {
        guard term == term.lowercased() else { return term }
        let letters = word.filter(\.isLetter)
        // A single capital letter ("P value") is a capital, not shouting.
        if letters.count >= 2, letters == letters.uppercased(), letters != letters.lowercased() {
            return term.uppercased()
        }
        if let first = word.first, first.isUppercase { return term.prefix(1).uppercased() + term.dropFirst() }
        return term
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
        /// Phonetic key. A mishearing sounds like the term, so this must
        /// equal the heard text's: "Cagle" reaches "Kaggle", "Mehra" does not
        /// reach "Mehta".
        let sound: String
        /// Whether the user added it. Their own terms are trusted further.
        let isUserTerm: Bool
        /// Has a capital of its own ("GitHub", "Kubernetes", "JSON").
        let hasOwnCasing: Bool
        /// A shipped, lowercase, single everyday word ("dataset", "runway").
        /// The recogniser knows these and both the split and joined forms are
        /// ordinary speech, so they are matched exactly and never joined or
        /// guessed toward.
        let isEverydayWord: Bool

        var isJoinTarget: Bool { !isEverydayWord }
    }

    private enum Probe {
        /// One word the spell checker does not know.
        case word
        /// Two words read as one.
        case joinedPair
    }

    private struct Terms {
        let all: [Term]
        let exact: [String: Term]
        var isEmpty: Bool { all.isEmpty }

        init(userTerms: [String], packTerms: [String], isEverydayTerm: (String) -> Bool) {
            var all: [Term] = []
            var exact: [String: Term] = [:]
            let vocabulary = userTerms.map { ($0, true) } + packTerms.map { ($0, false) }
            for (written, isUserTerm) in vocabulary {
                let core = written.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                let words = core.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                let key = words.joined().lowercased()
                // Earlier entries win, so the user's spelling beats a pack's.
                guard key.count >= 2, exact[key] == nil else { continue }
                let hasOwnCasing = core != core.lowercased()
                let term = Term(
                    core: core, key: key, keyCount: key.count, wordCount: words.count,
                    sound: PhoneticKey.key(key),
                    isUserTerm: isUserTerm,
                    hasOwnCasing: hasOwnCasing,
                    isEverydayWord: !isUserTerm && !hasOwnCasing && words.count == 1 && isEverydayTerm(core)
                )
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
        func best(for probe: String, as kind: Probe, userTermsOnly: Bool) -> Term? {
            let probeCount = probe.count
            let probeSound = PhoneticKey.key(probe)
            guard !probeSound.isEmpty else { return nil }
            var best: (term: Term, score: Double)?
            var runnerUp = 0.0
            for term in all where term.keyCount >= TermCorrector.minimumFuzzyLetters && !term.isEverydayWord {
                if userTermsOnly, !term.isUserTerm { continue }
                if kind == .word, term.wordCount != 1 { continue }
                let ratio = Double(Swift.min(probeCount, term.keyCount)) / Double(Swift.max(probeCount, term.keyCount))
                // Close in spelling is not enough: "local cost" is one letter
                // from "localhost" and is not it.
                guard ratio >= 0.6, term.sound == probeSound else { continue }
                let score = TextSimilarity.lengthPenalized(probe, term.key)
                if score > (best?.score ?? 0) {
                    runnerUp = best?.score ?? 0
                    best = (term, score)
                } else if score > runnerUp {
                    runnerUp = score
                }
            }
            let threshold = kind == .word ? TermCorrector.wordThreshold : TermCorrector.compoundThreshold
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
            // "Kaggle에": a particle written onto the word. Replacing the
            // token with the term would delete it.
            if word.unicodeScalars.contains(where: Self.isNonLatinLetter) { return true }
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

        private static func isNonLatinLetter(_ scalar: Unicode.Scalar) -> Bool {
            guard scalar.properties.isAlphabetic else { return false }
            // Basic Latin through Latin Extended-B, and Latin Extended Additional.
            return scalar.value > 0x024F && !(0x1E00...0x1EFF).contains(scalar.value)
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
