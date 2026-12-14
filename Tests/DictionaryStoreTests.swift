import Foundation

enum DictionaryStoreTests {
    static func run() {
        testManualTermsAndProjection()
        testManualAndLearnedTermsAreSeparate()
        testAcceptedSuggestionBecomesTheUsersOwnTerm()
        testConservativeLearning()
        testAutomaticLearningToggle()
        testManualEntryPromotesSuggestion()
        testLegacyMigrationRunsOnce()
        testPersistence()
        testConservativeCandidateExtraction()
        testDismissedSuggestionStaysDismissed()
        testDecodesEntriesStoredBeforeRanking()
        testPromptRankingOrder()
        testUsageMatchingRespectsWordBoundaries()
        testUsageIncrementsOnlyEnabledEntries()
        testStarAndUsagePersist()
        testExportDocumentRoundTrip()
        testImportMergesByTerm()
        testImportPersists()
        testMergedCorrections()
        testCandidatesDropEdgePunctuation()
        testCandidatesRejectContractionsButKeepPossessiveBase()
        testCandidatesRejectInterjections()
        testCapitalAfterAPauseIsSentenceInitial()
        testOrdinaryCapitalisedWordsAreNotEvidence()
        testJunkRegressionIsNeverLearned()
        testLearnedCleanupMergesAndRejects()
        testLearnedCleanupRunsOnceAndPersists()
    }

    private static func testLearnedCleanupMergesAndRejects() {
        let old = Date(timeIntervalSince1970: 1_000)
        let now = Date(timeIntervalSince1970: 2_000)
        func learned(_ term: String, _ status: DictionaryEntry.Status, count: Int, usage: Int = 0,
                     starred: Bool = false, enabled: Bool = true) -> DictionaryEntry {
            DictionaryEntry(term: term, source: .learned, status: status, isEnabled: enabled,
                            observationCount: count, starred: starred, usageCount: usage,
                            createdAt: old, updatedAt: old)
        }
        let manualStore = DictionaryEntry(term: "Store", source: .manual, status: .active, createdAt: old, updatedAt: old)
        let manualQuux = DictionaryEntry(term: "Quux", source: .manual, status: .active, createdAt: old, updatedAt: old)
        let starredBuy = learned("Buy", .active, count: 4, starred: true)
        let starredDotted = learned("Wibble.", .active, count: 3, starred: true)
        let input = [
            learned("API", .suggested, count: 1, usage: 2),
            manualStore,
            learned("API.", .suggested, count: 2, usage: 5),
            learned("Mac.", .active, count: 3),
            learned("I'm", .active, count: 6),
            learned("Uh-huh.", .active, count: 3),
            learned("Could", .active, count: 5),
            learned("Priya", .active, count: 4, usage: 1),
            starredBuy,
            starredDotted,
            learned("Siri", .active, count: 3),
            learned("Siri.", .rejected, count: 1, enabled: false),
            learned("Zorblax's", .suggested, count: 1),
            learned("Zorblax", .suggested, count: 1, enabled: false),
            manualQuux,
            learned("Quux.", .active, count: 3),
            learned("Store", .rejected, count: 1, enabled: false),
            learned("Free Flow", .active, count: 3)
        ]

        let cleaned = DictionaryStore.cleanedLearnedEntries(input, isOrdinary: isEveryday, at: now)
        func entry(_ term: String) -> DictionaryEntry? { cleaned.first { $0.term == term } }

        // Duplicates differing only by trailing punctuation merge into the
        // clean spelling: counts add up, usage keeps the maximum.
        let api = entry("API")!
        expectEqual(api.observationCount, 3)
        expectEqual(api.usageCount, 5)
        expectEqual(api.status, .active)
        expectEqual(api.createdAt, old)
        expect(entry("API.") == nil, "Left the dotted duplicate behind")
        // Possessive spellings merge into the base word; a disabled member keeps it disabled.
        let zorblax = entry("Zorblax")!
        expectEqual(zorblax.observationCount, 2)
        expectEqual(zorblax.status, .suggested)
        expect(!zorblax.isEnabled, "Re-enabled a word the user switched off")
        // A user's dismissal wins over a duplicate that is still active.
        expectEqual(entry("Siri")?.status, .rejected)
        expectEqual(cleaned.filter { $0.term.hasPrefix("Siri") }.count, 1)
        // Words the new rules would never learn are rejected, not deleted,
        // so they are not learned again.
        for term in ["Mac", "I'm", "Uh-huh", "Could"] {
            let junk = entry(term)
            expectEqual(junk?.status, .rejected)
            expectEqual(junk?.isEnabled, false)
            expectEqual(junk?.updatedAt, now)
        }
        // Real names survive untouched.
        expectEqual(entry("Priya")?.status, .active)
        expectEqual(entry("Priya")?.updatedAt, old)
        // Manual and starred entries are never touched.
        expectEqual(entry("Store"), manualStore)
        expectEqual(entry("Quux"), manualQuux)
        expectEqual(entry("Buy"), starredBuy)
        expectEqual(entry("Wibble."), starredDotted)
        // Imported phrases were never the learner's doing and are left alone.
        expectEqual(entry("Free Flow")?.status, .active)
        // A learned copy of a manual entry adds nothing and is dropped.
        expectEqual(cleaned.filter { $0.term.hasPrefix("Quux") }.count, 1)
        expectEqual(cleaned.filter { $0.term == "Store" }.count, 1)
        // Survivors keep their original order.
        expectEqual(cleaned.map(\.term), [
            "API", "Store", "Mac", "I'm", "Uh-huh", "Could", "Priya", "Buy", "Wibble.", "Siri", "Zorblax", "Quux", "Free Flow"
        ])
    }

    private static func testLearnedCleanupRunsOnceAndPersists() {
        let suite = "DictionaryStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func makeStore() -> DictionaryStore {
            DictionaryStore(defaults: defaults, storageKey: "entries", migrationKey: "migrated", legacyVocabularyKey: "legacy")
        }
        let store = makeStore()
        _ = try! store.addManual("Store")
        store.importEntries([
            DictionaryEntry(term: "Could", source: .learned, status: .active, observationCount: 3),
            DictionaryEntry(term: "Priya.", source: .learned, status: .active, observationCount: 3)
        ])

        var askedAbout: [String] = []
        store.cleanUpLearnedEntriesIfNeeded { terms in
            askedAbout = terms
            return isEveryday
        }
        expectEqual(askedAbout.sorted(), ["Could", "Priya."])
        expectEqual(store.activeLearnedTerms, ["Priya"])
        expectEqual(store.activeManualTerms, ["Store"])

        let reloaded = makeStore()
        expectEqual(reloaded.activeLearnedTerms, ["Priya"])
        expectEqual(reloaded.entries.first { $0.term == "Could" }?.status, .rejected)
        var ranAgain = false
        reloaded.cleanUpLearnedEntriesIfNeeded { _ in
            ranAgain = true
            return { _ in true }
        }
        expect(!ranAgain, "Cleanup ran a second time")
        expectEqual(reloaded.activeLearnedTerms, ["Priya"])
    }

    // MARK: - Learner hygiene

    /// Stand-in for the system spell checker: the lowercase everyday words
    /// it would know. Names and jargon are deliberately absent.
    private static let everydayWords: Set<String> = [
        "could", "buy", "write", "post", "store", "apple", "mode", "free", "flow",
        "ok", "okay", "no", "it", "us", "mac", "well", "known", "follow", "up",
        "today", "milk", "notes", "music", "sure", "fine", "launch", "deploy"
    ]

    private static func isEveryday(_ word: String) -> Bool { everydayWords.contains(word) }

    private static func testCandidatesDropEdgePunctuation() {
        let candidates = DictionaryTermLearner.candidates(
            from: "we tested the API. then the API again on Zorblax. and moved to Node.js. with gpt-4o, snake_case and k8s."
        )
        for term in candidates {
            guard let last = term.last else { continue }
            expect(last.isLetter || last.isNumber || last == "+", "Kept edge punctuation in \(term)")
        }
        expect(candidates.contains("API"), "Missed an acronym before a full stop")
        expect(candidates.contains("Zorblax"), "Missed a name before a full stop")
        expect(candidates.contains("Node.js"), "Lost inner punctuation of a technical term")
        expect(candidates.contains("gpt-4o"), "Missed a versioned model name")
        expect(candidates.contains("snake_case"), "Missed an underscored identifier")
        expect(candidates.contains("k8s"), "Missed a numeronym")
        expect(DictionaryTermLearner.candidates(from: "we ship C++ today").contains("C++"), "Trimmed a meaningful plus sign")
    }

    private static func testCandidatesRejectContractionsButKeepPossessiveBase() {
        let candidates = DictionaryTermLearner.candidates(
            from: "so I'm sure It's fine and I've seen Don't, we've read Zorblax's notes and Apple's notes, ask O'Malley",
            isOrdinary: isEveryday
        )
        for junk in ["I'm", "It's", "It", "I've", "Don't", "we've", "Apple's", "Apple", "Zorblax's"] {
            expect(!candidates.contains(junk), "Learned \(junk)")
        }
        expect(candidates.contains("Zorblax"), "Missed the name in a possessive")
        expect(candidates.contains("O'Malley"), "Rejected a name with an inner apostrophe")
        let curly = DictionaryTermLearner.candidates(from: "and I’m sure That’s it with Zorblax’s turn")
        expect(curly == ["Zorblax"], "Mishandled curly apostrophes: \(curly)")
    }

    private static func testCandidatesRejectInterjections() {
        let candidates = DictionaryTermLearner.candidates(
            from: "she said Uh-huh. then Mm-hmm, and Uh-oh and Hmmm and HMM and Mhm and Uh-Uh and OK and Okay too"
        )
        expect(candidates.isEmpty, "Learned interjections: \(candidates)")
    }

    private static func testCapitalAfterAPauseIsSentenceInitial() {
        let text = """
        I think, Could we… Buy it: Write it — Post it – Store it - Mode it; Free it "Flow" it (Grape) it
        Zorblax is a line start
        - Lemon
        • Melon
        * Cherry
        1) Mango
        """
        let candidates = DictionaryTermLearner.candidates(from: text)
        expect(candidates.isEmpty, "Learned capitals that follow a pause: \(candidates)")
        expect(DictionaryTermLearner.candidates(from: "ask Zorblax now") == ["Zorblax"], "Missed a mid-sentence name")
    }

    private static func testOrdinaryCapitalisedWordsAreNotEvidence() {
        let candidates = DictionaryTermLearner.candidates(
            from: "we could Buy the Store and the Apple Mode but OK NO IT US WRITE then ask Priya about Kubernetes, OAuth, gpt-4o, useEffect and MCP and APIs and a well-known follow-up",
            isOrdinary: isEveryday
        )
        expectEqual(candidates, ["Priya", "Kubernetes", "OAuth", "gpt-4o", "useEffect", "MCP", "APIs"])
        // Without spell-check knowledge, a capital mid-sentence still counts.
        expect(DictionaryTermLearner.candidates(from: "we went to the Store").contains("Store"), "Default changed behaviour")
        // The spell checker is asked about lowercase words on one line.
        expectEqual(DictionaryTermLearner.spellCheckInput(for: "Ask Priya\nabout MCP"), "ask priya about mcp")
    }

    /// The junk observed on real installs must never reach the Dictionary,
    /// while names and technical terms still do.
    private static func testJunkRegressionIsNeverLearned() {
        let dictations = [
            "Okay, Could you check this. Buy milk: Write notes — Post it, Store it, Apple Music Mode… Free Flow",
            "I'm sure It's fine, I've seen Don't and Apple's launch. Uh-huh. Mm-hmm, the PM. and Siri. on the Mac. with the NPU.",
            "then ask Priya to deploy Kubernetes with OAuth on gpt-4o, check useEffect and the MCP server today"
        ]
        let (store, defaults) = makeStore()
        defer { clear(defaults) }
        for _ in 0..<DictionaryStore.learningThreshold {
            for dictation in dictations {
                store.observe(candidateTerms: DictionaryTermLearner.candidates(from: dictation, isOrdinary: isEveryday))
            }
        }
        let junk = ["Okay", "Could", "Buy", "Write", "Post", "Store", "Apple", "Music", "Mode", "Free", "Flow",
                    "I'm", "It's", "I've", "Don't", "Apple's", "Uh-huh", "Uh-huh.", "Mm-hmm", "Mac", "Mac.",
                    "PM.", "Siri.", "NPU."]
        for term in junk {
            expect(!store.entries.contains { $0.term == term }, "Learned junk \(term)")
        }
        for term in ["Priya", "Kubernetes", "OAuth", "gpt-4o", "useEffect", "MCP", "Siri", "NPU", "PM"] {
            expect(store.activeLearnedTerms.contains(term), "Did not learn \(term)")
        }
        expect(store.entries.allSatisfy { !($0.term.last.map { ".,'’-".contains($0) } ?? false) }, "Stored a term with edge punctuation")
    }

    private static func testManualTermsAndProjection() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        let first = try! store.addManual("  Megaphone  ")
        _ = try! store.addManual("SpeechAnalyzer")
        expectEqual(store.activeTerms, ["Megaphone", "SpeechAnalyzer"])
        store.setEnabled(false, for: first.id)
        expectEqual(store.activeTermsText, "SpeechAnalyzer")
        expectThrows(.duplicateTerm) { try store.addManual("megaphone") }
        expectThrows(.emptyTerm) { try store.addManual("   ") }
    }

    private static func testAcceptedSuggestionBecomesTheUsersOwnTerm() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        store.observe(candidateTerms: ["Sarvam"])
        let suggestion = store.entries.first { $0.term == "Sarvam" }!
        // Pressing Add on a suggestion is the user vouching for the word.
        store.acceptSuggestion(id: suggestion.id)
        expectEqual(store.activeManualTerms, ["Sarvam"])
        expectEqual(store.activeLearnedTerms, [])
    }

    private static func testManualAndLearnedTermsAreSeparate() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        _ = try! store.addManual("Kaggle")
        for _ in 0..<DictionaryStore.learningThreshold { store.observe(candidateTerms: ["OpenAI"]) }
        // Only words the user typed in are safe to rewrite text toward;
        // learned words are recogniser hints.
        expectEqual(store.activeManualTerms, ["Kaggle"])
        expectEqual(store.activeLearnedTerms, ["OpenAI"])
        expectEqual(store.activeTerms.sorted(), ["Kaggle", "OpenAI"])
    }

    private static func testConservativeLearning() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        store.observe(candidateTerms: ["Kuber", "Kuber"])
        expectEqual(store.entries.first?.observationCount, 1)
        expectEqual(store.entries.first?.status, .suggested)
        expect(store.activeTerms.isEmpty, "A one-off suggestion became active")
        store.observe(candidateTerms: ["kuber"])
        expectEqual(store.entries.first?.observationCount, 2)
        store.observe(candidateTerms: ["Kuber"])
        expectEqual(store.entries.first?.status, .active)
        expectEqual(store.activeTerms, ["Kuber"])
    }

    private static func testManualEntryPromotesSuggestion() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        store.observe(candidateTerms: ["Obsidian"])
        let entry = try! store.addManual("Obsidian")
        expectEqual(entry.source, .manual)
        expectEqual(entry.status, .active)
        expectEqual(store.entries.count, 1)
    }

    private static func testAutomaticLearningToggle() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }
        store.automaticLearningEnabled = false
        store.observe(candidateTerms: ["Cursor"])
        expect(store.entries.isEmpty, "Learning toggle was ignored")

        let reloaded = DictionaryStore(
            defaults: defaults,
            storageKey: "entries",
            migrationKey: "migrated",
            legacyVocabularyKey: "legacy"
        )
        expect(!reloaded.automaticLearningEnabled, "Learning toggle was not persisted")
    }

    private static func testLegacyMigrationRunsOnce() {
        let suite = "DictionaryStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("Megaphone\nSpeechAnalyzer, Kuber; Foundation Models", forKey: "legacy")
        let store = DictionaryStore(
            defaults: defaults,
            storageKey: "entries",
            migrationKey: "migrated",
            legacyVocabularyKey: "legacy"
        )
        expectEqual(Set(store.activeTerms), Set(["Megaphone", "SpeechAnalyzer", "Kuber", "Foundation Models"]))

        defaults.set("A later legacy edit", forKey: "legacy")
        let reloaded = DictionaryStore(
            defaults: defaults,
            storageKey: "entries",
            migrationKey: "migrated",
            legacyVocabularyKey: "legacy"
        )
        expectEqual(Set(reloaded.activeTerms), Set(["Megaphone", "SpeechAnalyzer", "Kuber", "Foundation Models"]))
        defaults.removePersistentDomain(forName: suite)
    }

    private static func testPersistence() {
        let suite = "DictionaryStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = DictionaryStore(defaults: defaults, storageKey: "entries", migrationKey: "migrated")
        _ = try! store.addManual("Foundation Models")
        let reloaded = DictionaryStore(defaults: defaults, storageKey: "entries", migrationKey: "migrated")
        expectEqual(reloaded.activeTerms, ["Foundation Models"])
        defaults.removePersistentDomain(forName: suite)
    }

    private static func testConservativeCandidateExtraction() {
        let candidates = DictionaryTermLearner.candidates(
            from: "Please send this to Kuber and keep SpeechAnalyzer, GPT-5, and JSON intact."
        )
        expect(candidates.contains("Kuber"), "Missed a mid-sentence name")
        expect(candidates.contains("SpeechAnalyzer"), "Missed an internal-cap technical term")
        expect(candidates.contains("GPT-5"), "Missed a versioned technical term")
        expect(candidates.contains("JSON"), "Missed an acronym")
        expect(!candidates.contains("Please"), "Learned sentence-initial capitalization")
        expect(!candidates.contains("send"), "Learned an ordinary word")
    }

    private static func testDismissedSuggestionStaysDismissed() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }
        store.observe(candidateTerms: ["Kuber"])
        let entry = store.entries[0]
        store.dismissSuggestion(id: entry.id)
        store.observe(candidateTerms: ["Kuber"])
        expectEqual(store.entries[0].status, .rejected)
        expectEqual(store.entries[0].observationCount, 1)
        let restored = try! store.addManual("Kuber")
        expectEqual(restored.status, .active)
        expectEqual(restored.source, .manual)
    }

    private static func testDecodesEntriesStoredBeforeRanking() {
        let suite = "DictionaryStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        // A stored blob from before `starred`/`usageCount` existed.
        let legacyBlob = """
        [{"id":"1B8F4E2A-6C1D-4E5B-9A3F-2D7C8E0B4A61","term":"Megaphone","source":"manual",\
        "status":"active","isEnabled":true,"observationCount":0,"createdAt":776000000,"updatedAt":776000000}]
        """
        defaults.set(Data(legacyBlob.utf8), forKey: "entries")
        defaults.set(true, forKey: "migrated")
        let store = DictionaryStore(
            defaults: defaults,
            storageKey: "entries",
            migrationKey: "migrated",
            legacyVocabularyKey: "legacy"
        )
        expectEqual(store.entries.count, 1)
        expectEqual(store.entries.first?.term, "Megaphone")
        expectEqual(store.entries.first?.starred, false)
        expectEqual(store.entries.first?.usageCount, 0)
        expectEqual(store.activeTerms, ["Megaphone"])
        defaults.removePersistentDomain(forName: suite)
    }

    private static func testPromptRankingOrder() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        _ = try! store.addManual("Obsidian")
        _ = try! store.addManual("Kuber")
        let starredEntry = try! store.addManual("Zig")
        _ = try! store.addManual("Apple")
        store.setStarred(true, for: starredEntry.id)
        store.recordUsage(in: "Ship the Kuber build")
        store.recordUsage(in: "Ping Kuber about Obsidian")

        // Starred beats usage, usage beats alphabetical, alphabetical breaks ties.
        expectEqual(store.activeTerms, ["Zig", "Kuber", "Obsidian", "Apple"])
    }

    private static func testUsageMatchingRespectsWordBoundaries() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        _ = try! store.addManual("AI")
        store.recordUsage(in: "We maintain the daily chain")
        expectEqual(store.entries.first?.usageCount, 0)
        store.recordUsage(in: "The AI pipeline, obviously.")
        expectEqual(store.entries.first?.usageCount, 1)
        // Punctuation is a boundary; repeats within one dictation count once.
        store.recordUsage(in: "ai, ai everywhere")
        expectEqual(store.entries.first?.usageCount, 2)
        expect(DictionaryStore.containsWholeWord("Foundation Models", in: "use Foundation Models."), "Missed a multi-word phrase")
        expect(!DictionaryStore.containsWholeWord("Foundation Models", in: "foundation modelscope"), "Matched inside a longer word")
    }

    private static func testUsageIncrementsOnlyEnabledEntries() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        _ = try! store.addManual("SpeechAnalyzer")
        let disabled = try! store.addManual("Obsidian")
        store.setEnabled(false, for: disabled.id)
        store.observe(candidateTerms: ["Claurst"]) // suggested, not active
        store.recordUsage(in: "SpeechAnalyzer feeds Obsidian and Claurst")
        expectEqual(store.entries.first { $0.term == "SpeechAnalyzer" }?.usageCount, 1)
        expectEqual(store.entries.first { $0.term == "Obsidian" }?.usageCount, 0)
        expectEqual(store.entries.first { $0.term == "Claurst" }?.usageCount, 0)
    }

    private static func testStarAndUsagePersist() {
        let suite = "DictionaryStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = DictionaryStore(defaults: defaults, storageKey: "entries", migrationKey: "migrated")
        let entry = try! store.addManual("Megaphone")
        store.setStarred(true, for: entry.id)
        store.recordUsage(in: "Megaphone shipped")
        let reloaded = DictionaryStore(defaults: defaults, storageKey: "entries", migrationKey: "migrated")
        expectEqual(reloaded.entries.first?.starred, true)
        expectEqual(reloaded.entries.first?.usageCount, 1)
        defaults.removePersistentDomain(forName: suite)
    }

    private static func testExportDocumentRoundTrip() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        let starred = try! store.addManual("Megaphone")
        store.setStarred(true, for: starred.id)
        store.observe(candidateTerms: ["Kuber"])

        let document = store.exportDocument(exactCorrections: "mega phone → Megaphone")
        let decoded = try! DictionaryExportDocument.decode(try! document.encoded())

        expectEqual(decoded.megaphoneDictionaryVersion, DictionaryExportDocument.currentVersion)
        expectEqual(decoded.exactCorrections, "mega phone → Megaphone")
        // ISO-8601 drops sub-second precision, so compare everything but dates.
        expectEqual(decoded.entries.map(\.term), store.entries.map(\.term))
        expectEqual(decoded.entries.map(\.source), store.entries.map(\.source))
        expectEqual(decoded.entries.map(\.status), store.entries.map(\.status))
        expectEqual(decoded.entries.map(\.starred), store.entries.map(\.starred))
        expectEqual(decoded.entries.map(\.isEnabled), store.entries.map(\.isEnabled))
        expectEqual(decoded.entries.map(\.observationCount), store.entries.map(\.observationCount))
    }

    private static func testImportMergesByTerm() {
        let (store, defaults) = makeStore()
        defer { clear(defaults) }

        _ = try! store.addManual("Megaphone")
        store.observe(candidateTerms: ["Kuber"]) // local suggestion
        store.observe(candidateTerms: ["Cursor"])
        store.dismissSuggestion(id: store.entries.first { $0.term == "Cursor" }!.id)
        store.observe(candidateTerms: ["Claurst"])
        store.dismissSuggestion(id: store.entries.first { $0.term == "Claurst" }!.id)

        let imported = [
            // Duplicate of a local active entry: stars and usage merge in.
            DictionaryEntry(term: "megaphone", source: .manual, status: .active, starred: true, usageCount: 9),
            // Explicitly taught on the other Mac: activates the local suggestion.
            DictionaryEntry(term: "Kuber", source: .manual, status: .active),
            // A mere suggestion elsewhere must not resurrect a local rejection.
            DictionaryEntry(term: "Cursor", source: .learned, status: .suggested),
            // But an explicit activation elsewhere wins over a local rejection.
            DictionaryEntry(term: "claurst", source: .manual, status: .active),
            // Brand new term.
            DictionaryEntry(term: "SpeechAnalyzer", source: .manual, status: .active),
            DictionaryEntry(term: "   ", source: .manual, status: .active)
        ]
        let result = store.importEntries(imported)

        expectEqual(result.addedCount, 1)
        expectEqual(result.updatedCount, 3)
        let megaphone = store.entries.first { $0.term == "Megaphone" }!
        expectEqual(megaphone.starred, true)
        expectEqual(megaphone.usageCount, 9)
        expectEqual(store.entries.first { $0.term == "Kuber" }?.status, .active)
        expectEqual(store.entries.first { $0.term == "Cursor" }?.status, .rejected)
        let claurst = store.entries.first { $0.term == "Claurst" }!
        expectEqual(claurst.status, .active)
        expectEqual(claurst.source, .manual)
        expect(claurst.isEnabled, "Reactivated entry should be enabled")
        expectEqual(store.entries.first { $0.term == "SpeechAnalyzer" }?.status, .active)
        expectEqual(store.entries.count, 5)
    }

    private static func testImportPersists() {
        let suite = "DictionaryStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = DictionaryStore(defaults: defaults, storageKey: "entries", migrationKey: "migrated")
        store.importEntries([
            DictionaryEntry(term: "Obsidian", source: .manual, status: .active, starred: true, usageCount: 4)
        ])
        let reloaded = DictionaryStore(defaults: defaults, storageKey: "entries", migrationKey: "migrated")
        expectEqual(reloaded.activeTerms, ["Obsidian"])
        expectEqual(reloaded.entries.first?.starred, true)
        expectEqual(reloaded.entries.first?.usageCount, 4)
        defaults.removePersistentDomain(forName: suite)
    }

    private static func testMergedCorrections() {
        let merged = DictionaryStore.mergedCorrections(
            local: "mega phone → Megaphone\n",
            imported: "MEGA PHONE → Megaphone\nkuber → Kuber\n\nkuber → Kuber"
        )
        expectEqual(merged.text, "mega phone → Megaphone\nkuber → Kuber")
        expectEqual(merged.addedCount, 1)

        let fromEmpty = DictionaryStore.mergedCorrections(local: "", imported: "a → b")
        expectEqual(fromEmpty.text, "a → b")
        expectEqual(fromEmpty.addedCount, 1)

        let nothingNew = DictionaryStore.mergedCorrections(local: "a → b", imported: "a → b\n")
        expectEqual(nothingNew.text, "a → b")
        expectEqual(nothingNew.addedCount, 0)
    }

    private static func makeStore() -> (DictionaryStore, UserDefaults) {
        let suite = "DictionaryStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (
            DictionaryStore(defaults: defaults, storageKey: "entries", migrationKey: "migrated", legacyVocabularyKey: "legacy"),
            defaults
        )
    }

    private static func clear(_ defaults: UserDefaults) {
        guard let suite = defaults.volatileDomainNames.first(where: { $0.hasPrefix("DictionaryStoreTests.") }) else { return }
        defaults.removePersistentDomain(forName: suite)
    }

    private static func expectThrows(_ expected: DictionaryStoreError, operation: () throws -> Void) {
        do {
            try operation()
            fatalError("Expected \(expected)")
        } catch let error as DictionaryStoreError {
            expectEqual(error, expected)
        } catch {
            fatalError("Expected DictionaryStoreError, got \(error)")
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T) {
        if actual != expected { fatalError("Expected \(expected), got \(actual)") }
    }
}
