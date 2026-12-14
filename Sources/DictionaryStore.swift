import Foundation
import Combine

struct DictionaryEntry: Codable, Identifiable, Equatable {
    enum Source: String, Codable, CaseIterable {
        case manual
        case learned
    }

    enum Status: String, Codable, CaseIterable {
        case suggested
        case active
        case rejected
    }

    var id: UUID
    var term: String
    var source: Source
    var status: Status
    var isEnabled: Bool
    var observationCount: Int
    var starred: Bool
    var usageCount: Int
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        term: String,
        source: Source,
        status: Status,
        isEnabled: Bool = true,
        observationCount: Int = 0,
        starred: Bool = false,
        usageCount: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.term = term
        self.source = source
        self.status = status
        self.isEnabled = isEnabled
        self.observationCount = observationCount
        self.starred = starred
        self.usageCount = usageCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Entries stored before starring/usage ranking shipped lack these keys;
    /// decode them with safe defaults so existing dictionaries keep loading.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        term = try container.decode(String.self, forKey: .term)
        source = try container.decode(Source.self, forKey: .source)
        status = try container.decode(Status.self, forKey: .status)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        observationCount = try container.decode(Int.self, forKey: .observationCount)
        starred = try container.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        usageCount = try container.decodeIfPresent(Int.self, forKey: .usageCount) ?? 0
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    /// Prompt-facing ranking: starred terms first, then most-used, then
    /// alphabetical — so downstream caps (e.g. `prefix(40)`) keep the terms
    /// the user actually relies on.
    static func promptRanking(_ lhs: DictionaryEntry, _ rhs: DictionaryEntry) -> Bool {
        if lhs.starred != rhs.starred { return lhs.starred }
        if lhs.usageCount != rhs.usageCount { return lhs.usageCount > rhs.usageCount }
        return lhs.term.localizedCaseInsensitiveCompare(rhs.term) == .orderedAscending
    }
}

enum DictionaryStoreError: LocalizedError, Equatable {
    case emptyTerm
    case duplicateTerm

    var errorDescription: String? {
        switch self {
        case .emptyTerm: return "Enter a word or phrase."
        case .duplicateTerm: return "That word or phrase is already in your Dictionary."
        }
    }
}

/// Portable snapshot of the private Dictionary written by Export and read by
/// Import in Settings, so a second Mac can be taught from a file instead of
/// from scratch — no account or server involved. Dates are ISO-8601 so the
/// file stays human-readable and editable.
struct DictionaryExportDocument: Codable {
    static let currentVersion = 1

    var megaphoneDictionaryVersion: Int
    var exportedAt: Date
    var entries: [DictionaryEntry]
    var exactCorrections: String

    init(entries: [DictionaryEntry], exactCorrections: String, exportedAt: Date = Date()) {
        self.megaphoneDictionaryVersion = Self.currentVersion
        self.exportedAt = exportedAt
        self.entries = entries
        self.exactCorrections = exactCorrections
    }

    /// Only the version key and entries are required, so a hand-trimmed file
    /// (for example one with corrections removed) still imports.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        megaphoneDictionaryVersion = try container.decode(Int.self, forKey: .megaphoneDictionaryVersion)
        exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        entries = try container.decodeIfPresent([DictionaryEntry].self, forKey: .entries) ?? []
        exactCorrections = try container.decodeIfPresent(String.self, forKey: .exactCorrections) ?? ""
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> DictionaryExportDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(DictionaryExportDocument.self, from: data)
    }
}

struct DictionaryImportResult: Equatable {
    var addedCount = 0
    var updatedCount = 0
}

/// Local, privacy-preserving vocabulary used by speech recognition and cleanup.
/// Learned entries remain suggestions until independently observed several times.
final class DictionaryStore: ObservableObject {
    static let learningThreshold = 3
    static let learnedEntryLimit = 300
    static let suggestionLimit = 100
    static let shared = DictionaryStore()

    @Published private(set) var entries: [DictionaryEntry]
    @Published var automaticLearningEnabled: Bool {
        didSet { defaults.set(automaticLearningEnabled, forKey: automaticLearningKey) }
    }

    private let defaults: UserDefaults
    private let storageKey: String
    private let migrationKey: String
    private let legacyVocabularyKey: String
    private let automaticLearningKey: String
    private let learnedCleanupKey: String

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "dictionary_entries_v1",
        migrationKey: String = "dictionary_migrated_custom_vocabulary_v1",
        legacyVocabularyKey: String = "custom_vocabulary",
        automaticLearningKey: String = "dictionary_automatic_learning_enabled",
        learnedCleanupKey: String = "dictionary_learned_cleanup_v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.migrationKey = migrationKey
        self.legacyVocabularyKey = legacyVocabularyKey
        self.automaticLearningKey = automaticLearningKey
        self.learnedCleanupKey = learnedCleanupKey
        self.entries = Self.load(from: defaults, key: storageKey)
        self.automaticLearningEnabled = defaults.object(forKey: automaticLearningKey) == nil
            ? true
            : defaults.bool(forKey: automaticLearningKey)
        migrateLegacyVocabularyIfNeeded()
    }

    var activeTerms: [String] { activeTerms(from: nil) }

    /// Terms the user typed in themselves. These are the only Dictionary
    /// words text may be rewritten toward.
    var activeManualTerms: [String] { activeTerms(from: .manual) }

    /// Terms picked up by automatic learning. They bias the recogniser but
    /// are never replacement targets: nobody vouched for them.
    var activeLearnedTerms: [String] { activeTerms(from: .learned) }

    private func activeTerms(from source: DictionaryEntry.Source?) -> [String] {
        entries
            .filter { $0.status == .active && $0.isEnabled && (source == nil || $0.source == source) }
            .sorted(by: DictionaryEntry.promptRanking)
            .map(\.term)
    }

    /// Projection consumed by the existing newline-delimited vocabulary pipeline.
    var activeTermsText: String { activeTerms.joined(separator: "\n") }

    @discardableResult
    func addManual(_ term: String, at date: Date = Date()) throws -> DictionaryEntry {
        let term = Self.cleaned(term)
        guard !term.isEmpty else { throw DictionaryStoreError.emptyTerm }

        if let index = index(of: term) {
            guard entries[index].status != .active else {
                throw DictionaryStoreError.duplicateTerm
            }
            entries[index].term = term
            entries[index].source = .manual
            entries[index].status = .active
            entries[index].isEnabled = true
            entries[index].updatedAt = date
            persist()
            return entries[index]
        }

        let entry = DictionaryEntry(
            term: term,
            source: .manual,
            status: .active,
            isEnabled: true,
            observationCount: 0,
            createdAt: date,
            updatedAt: date
        )
        entries.append(entry)
        persist()
        return entry
    }

    func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        persist()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].isEnabled = enabled
        entries[index].updatedAt = Date()
        persist()
    }

    func setStarred(_ starred: Bool, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].starred = starred
        entries[index].updatedAt = Date()
        persist()
    }

    /// Counts which enabled entries a finished dictation actually used, so the
    /// vocabulary ranking favors terms that keep showing up. Called once per
    /// successful dictation with the final pasted transcript; scans enabled
    /// active entries in a single pass and persists at most once.
    func recordUsage(in transcript: String) {
        let transcript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else { return }
        var didIncrement = false
        for index in entries.indices where entries[index].status == .active && entries[index].isEnabled {
            guard Self.containsWholeWord(entries[index].term, in: transcript) else { continue }
            entries[index].usageCount += 1
            didIncrement = true
        }
        if didIncrement { persist() }
    }

    /// Case- and diacritic-insensitive containment that only matches at word
    /// boundaries, so "AI" never matches inside "maintain".
    static func containsWholeWord(_ term: String, in text: String) -> Bool {
        guard !term.isEmpty else { return false }
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let found = text.range(
                  of: term,
                  options: [.caseInsensitive, .diacriticInsensitive],
                  range: searchStart..<text.endIndex
              ) {
            let boundedBefore = found.lowerBound == text.startIndex
                || !isWordCharacter(text[text.index(before: found.lowerBound)])
            let boundedAfter = found.upperBound == text.endIndex
                || !isWordCharacter(text[found.upperBound])
            if boundedBefore && boundedAfter { return true }
            searchStart = text.index(after: found.lowerBound)
        }
        return false
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    func acceptSuggestion(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].status = .active
        entries[index].isEnabled = true
        entries[index].updatedAt = Date()
        persist()
    }

    func dismissSuggestion(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].status = .rejected
        entries[index].isEnabled = false
        entries[index].updatedAt = Date()
        persist()
    }

    /// Records terms proposed by the on-device intelligence layer. A term is
    /// counted at most once per transcript/call, and activates after repeated
    /// observations rather than trusting a one-off recognition mistake.
    func observe(candidateTerms: [String], at date: Date = Date()) {
        guard automaticLearningEnabled else { return }
        let uniqueTerms = Dictionary(grouping: candidateTerms.map(Self.cleaned).filter { !$0.isEmpty }) {
            Self.canonical($0)
        }.compactMap { $0.value.first }

        guard !uniqueTerms.isEmpty else { return }
        let rejected = entries
            .filter { $0.source == .learned && $0.status == .rejected }
            .sorted { $0.updatedAt < $1.updatedAt }
        if rejected.count > Self.learnedEntryLimit {
            let expiredIDs = Set(rejected.prefix(rejected.count - Self.learnedEntryLimit).map(\.id))
            entries.removeAll { expiredIDs.contains($0.id) }
        }
        for term in uniqueTerms {
            if let index = index(of: term) {
                guard entries[index].source == .learned,
                      entries[index].status != .rejected else { continue }
                entries[index].observationCount += 1
                if entries[index].observationCount >= Self.learningThreshold {
                    entries[index].status = .active
                }
                entries[index].updatedAt = date
            } else {
                let learnedEntries = entries.filter { $0.source == .learned && $0.status != .rejected }
                guard learnedEntries.count < Self.learnedEntryLimit,
                      learnedEntries.filter({ $0.status == .suggested }).count < Self.suggestionLimit else {
                    continue
                }
                entries.append(DictionaryEntry(
                    term: term,
                    source: .learned,
                    status: Self.learningThreshold <= 1 ? .active : .suggested,
                    isEnabled: true,
                    observationCount: 1,
                    createdAt: date,
                    updatedAt: date
                ))
            }
        }
        persist()
    }

    func exportDocument(exactCorrections: String, exportedAt: Date = Date()) -> DictionaryExportDocument {
        DictionaryExportDocument(entries: entries, exactCorrections: exactCorrections, exportedAt: exportedAt)
    }

    /// Merges entries from an exported Dictionary file; nothing local is ever
    /// removed. Terms match case- and diacritic-insensitively. An imported
    /// active entry re-activates a local suggestion or rejection (the other
    /// machine's explicit teaching wins), while an imported suggestion never
    /// overrides a local rejection. Counters keep the larger value so ranking
    /// survives the move. Learned additions respect the usual limits.
    @discardableResult
    func importEntries(_ imported: [DictionaryEntry], at date: Date = Date()) -> DictionaryImportResult {
        var result = DictionaryImportResult()
        var didChange = false
        for entry in imported {
            let term = Self.cleaned(entry.term)
            guard !term.isEmpty else { continue }
            if let index = index(of: term) {
                let before = entries[index]
                var local = before
                if entry.status == .active && local.status != .active {
                    local.status = .active
                    local.isEnabled = entry.isEnabled
                }
                if entry.source == .manual { local.source = .manual }
                local.starred = local.starred || entry.starred
                local.observationCount = max(local.observationCount, entry.observationCount)
                local.usageCount = max(local.usageCount, entry.usageCount)
                guard local != before else { continue }
                if local.status != before.status || local.source != before.source
                    || local.starred != before.starred || local.isEnabled != before.isEnabled {
                    result.updatedCount += 1
                }
                local.updatedAt = date
                entries[index] = local
                didChange = true
            } else {
                if entry.source == .learned && entry.status != .rejected {
                    let learned = entries.filter { $0.source == .learned && $0.status != .rejected }
                    guard learned.count < Self.learnedEntryLimit else { continue }
                    if entry.status == .suggested,
                       learned.filter({ $0.status == .suggested }).count >= Self.suggestionLimit {
                        continue
                    }
                }
                entries.append(DictionaryEntry(
                    term: term,
                    source: entry.source,
                    status: entry.status,
                    isEnabled: entry.isEnabled,
                    observationCount: entry.observationCount,
                    starred: entry.starred,
                    usageCount: entry.usageCount,
                    createdAt: entry.createdAt,
                    updatedAt: date
                ))
                // Imported rejections still suppress future suggestions, but
                // they are invisible in the UI, so don't count them as added.
                if entry.status != .rejected { result.addedCount += 1 }
                didChange = true
            }
        }
        if didChange { persist() }
        return result
    }

    /// Appends imported "heard → wanted" correction lines that aren't already
    /// present locally (compared case-insensitively), preserving local order
    /// and leaving local lines untouched.
    static func mergedCorrections(local: String, imported: String) -> (text: String, addedCount: Int) {
        func normalized(_ line: String) -> String {
            line.trimmingCharacters(in: .whitespaces).lowercased()
        }
        var seen = Set(local.components(separatedBy: "\n").map(normalized).filter { !$0.isEmpty })
        var appended: [String] = []
        for line in imported.components(separatedBy: "\n") {
            let key = normalized(line)
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            appended.append(line.trimmingCharacters(in: .whitespaces))
        }
        guard !appended.isEmpty else { return (local, 0) }
        let trimmedLocal = local.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmedLocal.isEmpty
            ? appended.joined(separator: "\n")
            : trimmedLocal + "\n" + appended.joined(separator: "\n")
        return (text, appended.count)
    }

    private func migrateLegacyVocabularyIfNeeded() {
        guard !defaults.bool(forKey: migrationKey) else { return }
        let legacy = defaults.string(forKey: legacyVocabularyKey) ?? ""
        let terms = legacy
            .components(separatedBy: CharacterSet(charactersIn: "\n,;"))
            .map(Self.cleaned)
            .filter { !$0.isEmpty }

        let now = Date()
        for term in terms where index(of: term) == nil {
            entries.append(DictionaryEntry(
                term: term,
                source: .manual,
                status: .active,
                isEnabled: true,
                createdAt: now,
                updatedAt: now
            ))
        }
        persist()
        defaults.set(true, forKey: migrationKey)
    }

    /// One-time tidy of words learned before the learner's hygiene rules
    /// (see `cleanedLearnedEntries`). `makeIsOrdinary` receives the learned
    /// terms and returns the everyday-word check; it is only called when the
    /// cleanup actually runs, so the app can spell-check them lazily.
    func cleanUpLearnedEntriesIfNeeded(
        makeIsOrdinary: ([String]) -> (String) -> Bool,
        at date: Date = Date()
    ) {
        guard !defaults.bool(forKey: learnedCleanupKey) else { return }
        let learnedTerms = entries.filter { $0.source == .learned }.map(\.term)
        if !learnedTerms.isEmpty {
            let cleaned = Self.cleanedLearnedEntries(entries, isOrdinary: makeIsOrdinary(learnedTerms), at: date)
            if cleaned != entries {
                entries = cleaned
                persist()
            }
        }
        defaults.set(true, forKey: learnedCleanupKey)
    }

    /// Applies the learner's rules to entries it learned earlier. Learned
    /// spellings that differ only by edge punctuation or a possessive
    /// ("API." / "API", "Name's" / "Name") merge into one clean entry with
    /// their sightings added up; a dismissal or a switched-off copy wins.
    /// Words the learner would no longer propose (contractions, fillers,
    /// everyday words) become rejected so they are not learned again.
    /// Manual and starred entries are never changed, and a learned copy of
    /// one of them is dropped.
    static func cleanedLearnedEntries(
        _ entries: [DictionaryEntry],
        isOrdinary: (String) -> Bool,
        at date: Date = Date()
    ) -> [DictionaryEntry] {
        func isProtected(_ entry: DictionaryEntry) -> Bool { entry.source != .learned || entry.starred }
        let protectedKeys = Set(entries.filter(isProtected).map { canonical($0.term) })

        struct Group { var position: Int; var members: [DictionaryEntry]; var term: String; var learnable: Bool }
        var groups: [String: Group] = [:]
        var output: [DictionaryEntry?] = []
        for entry in entries {
            // Phrases only arrive by import; the learner never proposed them.
            if isProtected(entry) || entry.term.contains(where: \.isWhitespace) {
                output.append(entry)
                continue
            }
            let tidy = DictionaryTermLearner.trimmed(cleaned(entry.term))
            let learnable = DictionaryTermLearner.learnableTerm(tidy, isOrdinary: isOrdinary)
            let term = learnable ?? tidy
            let key = canonical(term)
            guard !key.isEmpty, !protectedKeys.contains(key) else { continue }
            if var group = groups[key] {
                // Keep the spelling seen most often, preferring a learnable one.
                let mostSeen = entry.observationCount > group.members.map(\.observationCount).max()!
                if (learnable != nil && !group.learnable)
                    || ((learnable != nil) == group.learnable && mostSeen) {
                    group.term = term
                }
                group.learnable = group.learnable || learnable != nil
                group.members.append(entry)
                groups[key] = group
            } else {
                groups[key] = Group(position: output.count, members: [entry], term: term, learnable: learnable != nil)
                output.append(nil)
            }
        }

        for group in groups.values {
            let members = group.members
            let survivor = members.max { $0.observationCount < $1.observationCount } ?? members[0]
            var merged = survivor
            merged.term = group.term
            merged.observationCount = members.reduce(0) { $0 + $1.observationCount }
            merged.usageCount = members.map(\.usageCount).max() ?? 0
            merged.createdAt = members.map(\.createdAt).min() ?? survivor.createdAt
            merged.isEnabled = members.allSatisfy(\.isEnabled)
            if !group.learnable || members.contains(where: { $0.status == .rejected }) {
                merged.status = .rejected
                merged.isEnabled = false
            } else if members.contains(where: { $0.status == .active })
                        || merged.observationCount >= learningThreshold {
                merged.status = .active
            } else {
                merged.status = .suggested
            }
            if members.count > 1 || merged != survivor { merged.updatedAt = date }
            output[group.position] = merged
        }
        return output.compactMap { $0 }
    }

    private func index(of term: String) -> Int? {
        let canonicalTerm = Self.canonical(term)
        return entries.firstIndex { Self.canonical($0.term) == canonicalTerm }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private static func load(from defaults: UserDefaults, key: String) -> [DictionaryEntry] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([DictionaryEntry].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func cleaned(_ term: String) -> String {
        term
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func canonical(_ term: String) -> String {
        cleaned(term).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

enum DictionaryTermLearner {
    private static let commonWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "but", "by", "can", "do", "for",
        "from", "had", "has", "have", "he", "her", "here", "his", "how", "i", "if",
        "in", "is", "it", "its", "just", "me", "my", "no", "not", "of", "on", "or",
        "our", "please", "she", "so", "that", "the", "their", "them", "then", "there",
        "they", "this", "to", "up", "us", "was", "we", "were", "what", "when", "where",
        "which", "who", "will", "with", "would", "yes", "you", "your"
    ]

    /// Endings that make an apostrophe word a contraction ("don't", "I'm",
    /// "we've"). Compared after folding curly apostrophes to straight ones.
    private static let contractionEndings = ["n't", "'m", "'re", "'ve", "'ll", "'d"]

    /// Words whose "'s" is "is"/"us"/"has" rather than a possessive.
    private static let apostropheSContractions: Set<String> = [
        "let", "it", "that", "what", "there", "here", "where", "who", "how", "when",
        "why", "he", "she", "everyone", "everybody", "someone", "somebody", "nobody"
    ]

    /// Backchannels and fillers, compared folded with hyphens removed.
    private static let interjections: Set<String> = [
        "ok", "okay", "yeah", "yep", "yup", "nope", "nah", "wow", "oops", "whoa",
        "aha", "heh", "ugh", "mmhmm", "uhuh"
    ]

    /// Fillers people stretch ("Hmmm", "Uhhh", "Mm-hmm"), compared with
    /// hyphens removed and repeated letters collapsed.
    private static let elongatedInterjections: Set<String> = [
        "hm", "m", "mh", "mhm", "um", "uh", "uhuh", "uhoh", "er", "erm", "ah", "oh",
        "huh", "eh", "sh"
    ]

    /// Characters after which the recogniser starts a capital even though no
    /// sentence ended: pauses, dashes, list bullets, quotes and brackets.
    private static let pauseBoundaries: Set<Character> = [
        ".", "!", "?", ",", ";", ":", "…", "—", "–", "-", "•", "·", "*",
        "\"", "“", "”", "'", "‘", "’", "«", "»", "„", "(", "[", "{", ")", "]", "}"
    ]

    /// Punctuation that can trail a recognised word but is never part of the
    /// term: "API." or "users'" or "Uh-". A trailing "+" stays ("C++").
    private static let trailingJunk = CharacterSet(charactersIn: ".'’-_")

    /// Finds conservative names and technical tokens worth observing. A
    /// candidate still needs three separate successful dictations before the
    /// store activates it, so this intentionally favors precision over recall.
    ///
    /// `isOrdinary` answers whether a lowercase word is an everyday dictionary
    /// word (the app backs it with the system spell checker). A capital alone
    /// never makes an everyday word a name, so such words are skipped; the
    /// default treats nothing as ordinary.
    static func candidates(from transcript: String, isOrdinary: (String) -> Bool = { _ in false }) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"[\p{L}\p{N}][\p{L}\p{N}'’._+-]{1,63}"#
        ) else { return [] }

        let nsTranscript = transcript as NSString
        let matches = regex.matches(
            in: transcript,
            range: NSRange(location: 0, length: nsTranscript.length)
        )

        return matches.compactMap { match in
            let prefix = nsTranscript.substring(to: match.range.location)
            return learnableTerm(
                nsTranscript.substring(with: match.range),
                isSentenceInitial: isSentenceInitial(after: prefix),
                isOrdinary: isOrdinary
            )
        }
    }

    /// The form of `token` worth learning, or nil if it should never be
    /// learned. `isSentenceInitial` marks a capital the recogniser would
    /// have written anyway; the default judges the token as if it appeared
    /// mid-sentence, which is the most permissive reading.
    static func learnableTerm(
        _ token: String,
        isSentenceInitial: Bool = false,
        isOrdinary: (String) -> Bool = { _ in false }
    ) -> String? {
        var term = trimmed(token)
        guard term.count >= 2,
              !term.contains("@"),
              !term.lowercased().hasPrefix("http") else { return nil }

        if term.contains(where: { $0 == "'" || $0 == "’" }) {
            let straight = term.lowercased().replacingOccurrences(of: "’", with: "'")
            if contractionEndings.contains(where: straight.hasSuffix) { return nil }
            if straight.hasSuffix("'s") {
                // Possessive: only the base word can be a name.
                let base = String(term.dropLast(2))
                guard !apostropheSContractions.contains(fold(base)) else { return nil }
                term = trimmed(base)
                guard term.count >= 2 else { return nil }
            }
        }

        let folded = fold(term)
        guard !commonWords.contains(folded), !isInterjection(folded) else { return nil }

        let runs = term.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        // Dotted initialisms such as "e.g" or "U.S" carry no single word.
        guard !term.contains(".") || runs.contains(where: { $0.count > 1 }) else { return nil }

        let letters = term.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return nil }
        let uppercaseCount = letters.filter { CharacterSet.uppercaseLetters.contains($0) }.count
        let lowercaseCount = letters.filter { CharacterSet.lowercaseLetters.contains($0) }.count
        let hasNumber = term.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
        let hasCodeSeparator = term.contains("_") || term.contains("+")
        // "useEffect", "iPhone" (lower then upper) or "OAuth" (a capital
        // run that ends inside a word).
        let characters = Array(term)
        let hasCamelCapital = characters.indices.dropFirst().contains { index in
            guard characters[index].isUppercase else { return false }
            if characters[index - 1].isLowercase { return true }
            return characters[index - 1].isUppercase
                && index + 1 < characters.count && characters[index + 1].isLowercase
        }
        let isAcronym = uppercaseCount >= 2 && lowercaseCount == 0
        // "APIs" is the acronym "API" in the plural.
        let isAcronymPlural = term.count >= 3 && term.hasSuffix("s")
            && term.dropLast().allSatisfy { $0.isUppercase || !$0.isLetter }
        let startsWithCapital = term.first?.isUppercase == true

        // Digits, code separators and capitals inside a word are evidence of
        // their own; an everyday word cannot produce them by accident.
        if hasNumber || hasCodeSeparator || (hasCamelCapital && !isAcronymPlural) { return term }

        let ordinary = isOrdinaryTerm(isAcronymPlural ? String(term.dropLast()) : term, isOrdinary: isOrdinary)
        // An everyday word in capitals ("OK", "IT") or hyphenated from
        // everyday words ("follow-up") is not a term.
        if isAcronym || isAcronymPlural || term.contains("-") { return ordinary ? nil : term }
        // A capital away from a pause is likely a proper name, unless the
        // word is an everyday word that merely got capitalised.
        if startsWithCapital && !isSentenceInitial { return ordinary ? nil : term }
        return nil
    }

    /// Lowercase, newline-free copy of `text` for the spell check behind
    /// `isOrdinary`: lowercasing stops a capital making a name the spell
    /// checker happens to know ("Priya") look ordinary, and line breaks are
    /// removed because a word at the start of a line is never flagged.
    static func spellCheckInput(for text: String) -> String {
        text.lowercased().components(separatedBy: .newlines).joined(separator: " ")
    }

    /// Strips punctuation from both ends, keeping a trailing "+" ("C++").
    static func trimmed(_ token: String) -> String {
        var scalars = Substring(token).unicodeScalars
        while let first = scalars.first, !CharacterSet.alphanumerics.contains(first) {
            scalars.removeFirst()
        }
        while let last = scalars.last,
              trailingJunk.contains(last) || !(CharacterSet.alphanumerics.contains(last) || last == "+") {
            scalars.removeLast()
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// True when the text before a token ends a sentence, a line or a pause
    /// (comma, colon, dash, bullet, quote, bracket), after which the
    /// recogniser capitalises regardless of whether the word is a name.
    static func isSentenceInitial(after prefix: String) -> Bool {
        for character in prefix.reversed() {
            if character.isNewline { return true }
            if character.isWhitespace { continue }
            return pauseBoundaries.contains(character)
        }
        return true
    }

    private static func isOrdinaryTerm(_ term: String, isOrdinary: (String) -> Bool) -> Bool {
        let runs = term.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard !runs.isEmpty else { return false }
        return runs.allSatisfy { run in
            guard !run.contains(where: \.isNumber) else { return false }
            let lowercase = run.lowercased()
            return commonWords.contains(fold(lowercase)) || isOrdinary(lowercase)
        }
    }

    private static func isInterjection(_ folded: String) -> Bool {
        let joined = folded.replacingOccurrences(of: "-", with: "")
        if interjections.contains(joined) { return true }
        var collapsed = ""
        for character in joined where character != collapsed.last { collapsed.append(character) }
        if elongatedInterjections.contains(collapsed) { return true }
        // "haha", "hahaha".
        return collapsed.range(of: "^(ha)+h?$", options: .regularExpression) != nil
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}
