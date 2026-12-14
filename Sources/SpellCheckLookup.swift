import AppKit

/// What the system spell checker knows, asked the way `TermCorrector` needs:
/// shared by dictation and meeting notes so both judge "ordinary word" the
/// same way. AppKit, so it lives on the main actor; the matching that uses
/// its answers does not.
@MainActor
final class SpellCheckLookup {
    private var everydayCache: (terms: [String], language: String?, everyday: Set<String>)?

    nonisolated init() {}

    /// Every word in `text` the system spell checker does not recognise, as
    /// written. One pass over the whole text rather than a round trip to the
    /// spell server per word; a phrase flagged whole is re-asked word by word
    /// (see `TermCorrector.unknownWords(inFlagged:isKnown:)`).
    func unknownWords(in text: String, languagePreference: String) -> Set<String> {
        let source = text as NSString
        let flagged = NSSpellChecker.shared.check(
            text,
            range: NSRange(location: 0, length: source.length),
            types: NSTextCheckingResult.CheckingType.spelling.rawValue,
            options: nil,
            inSpellDocumentWithTag: 0,
            orthography: nil,
            wordCount: nil
        )
        return TermCorrector.unknownWords(
            inFlagged: flagged.map { source.substring(with: $0.range) },
            isKnown: { self.isKnown($0, languagePreference: languagePreference) }
        )
    }

    /// Whether one word, on its own, is in the chosen language's lexicon.
    /// The language is pinned: left to guess from a single word, the checker
    /// accepts it if it is a word in ANY language the Mac is set up for, so
    /// almost nothing would ever count as misheard.
    func isKnown(_ word: String, languagePreference: String) -> Bool {
        NSSpellChecker.shared.checkSpelling(
            of: word,
            startingAt: 0,
            language: Self.language(for: languagePreference),
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil
        ).location == NSNotFound
    }

    /// The single-word pack terms the spell checker knows. Each is asked
    /// about on its own — checked as one text, multi-word terms get flagged
    /// whole and their everyday words ("cap table") would look unknown. Packs
    /// rarely change, so the answer is kept.
    func everydayPackTerms(in packTerms: [String], languagePreference: String) -> Set<String> {
        let language = Self.language(for: languagePreference)
        if let cached = everydayCache, cached.terms == packTerms, cached.language == language { return cached.everyday }
        let everyday = Set(packTerms.filter { term in
            !term.contains(where: { !$0.isLetter && !$0.isNumber }) && isKnown(term, languagePreference: languagePreference)
        })
        everydayCache = (packTerms, language, everyday)
        return everyday
    }

    /// The spell-check language matching what is being transcribed: the
    /// chosen transcription language when the checker has it, else its own
    /// default.
    static func language(for preference: String) -> String? {
        let checker = NSSpellChecker.shared
        let chosen = preference.replacingOccurrences(of: "-", with: "_")
        let candidates = [chosen, String(chosen.prefix(2)), checker.language()]
        return candidates.first { checker.availableLanguages.contains($0) }
    }
}
