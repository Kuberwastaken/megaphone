import Foundation

enum MeetingLogicTests {
    static func run() {
        testMergeOrdersAndJoinsSameSpeaker()
        testTimestampFormatting()
        testChunkerWaitsForEnoughSpeech()
        testChunkerRespectsTokenBudget()
        testChunkerForceFlushesTail()
        testRelativePathIsChronological()
        testFilenameSanitization()
        testSeriesKeyIgnoresDates()
        testMarkdownHasFrontMatterNotesAndTranscript()
        testMarkdownFallsBackToRollingState()
        testActionItemsDedupe()
        testStringsDedupe()
        testOwnerGroundingAndListHeadings()
        testEchoRemoval()
        testTemplateSuggestion()
        testLegacyRecordDecodes()
        testRetrievalRanking()
        testRetrievalDateWindow()
        testRetrievalContextBlock()
        testPreviousInSeries()
        testLibraryIndexFiles()
        testUserNoteAttribution()
        testActionItemNormalization()
        testNonDecisionsAndBullets()
        testCallDebouncer()
        testAutoStartDecision()
        testMeetingCorrection()
        testDiarizationHarness()
        testCoverageBuckets()
        testParticipantNameFilter()
        testSpeakerClusters()
        testTermCorrection()
        testPhoneticCorrection()
        testTranscriptCleanup()
        testFrontmatterExtras()
        testContextPacks()
        testNotesQualityGuards()
    }

    private static func testNotesQualityGuards() {
        // Generic process questions with a specific object are still caught.
        expect(MeetingNotesCleanup.isGenericItem("What are the next steps for the outbound pipeline?"), "next-steps-for-X is generic")
        expect(MeetingNotesCleanup.isGenericItem("How can we ensure the pipeline is secure and efficient?"), "ensure-X is generic")
        expect(!MeetingNotesCleanup.isGenericItem("Should we cache the Freshdesk responses?"), "a real question survives")

        // Run-on garbled action items are dropped; clean ones kept.
        let items = MeetingNotesCleanup.dedupedActionItems([
            MeetingActionItem(task: "Find every single trace of any political data set at all the script from which is on hugging face", owner: "You"),
            MeetingActionItem(task: "Update the Almond pipeline documentation", owner: "Manan"),
        ])
        expectEqual(items.map(\.task), ["Update the Almond pipeline documentation"])

        // A decision that restates an action item is removed from decisions.
        let decisions = MeetingNotesCleanup.decisions(
            ["Resolve the security issues with Hive", "Ship the beta on Friday"],
            excludingTasks: ["Resolve security issues with Hive"])
        expectEqual(decisions, ["Ship the beta on Friday"])

        // Summary strips the leaked section names from a comma enumeration.
        expectEqual(
            MeetingNotesCleanup.cleanedSummary("Manan discussed the pipeline, security, India Flash, decisions, action items, and open questions."),
            "Manan discussed the pipeline, security, India Flash.")
    }

    private static func testContextPacks() {
        let software = ContextPack(id: "sw", name: "SW", terms: ["cache", "Kubernetes"], appBundleIDs: ["com.microsoft.VSCode"])
        let design = ContextPack(id: "ds", name: "DS", terms: ["bezier"], urlPatterns: ["figma.com"])
        let personal = ContextPack(id: "me", name: "Me", terms: ["Freshdesk"], alwaysOn: true)
        let all = [software, design, personal]

        // App match + always-on stack; no URL.
        let inEditor = PackResolver.packs(forApp: "com.microsoft.VSCode", url: nil, enabledPacks: all)
        expectEqual(inEditor.map(\.id), ["sw", "me"])
        // URL match (Figma in a browser) + always-on; no app match.
        let inFigma = PackResolver.packs(forApp: "com.google.Chrome", url: "https://www.figma.com/file/abc", enabledPacks: all)
        expectEqual(inFigma.map(\.id), ["ds", "me"])
        // Unrelated app → only always-on applies.
        expectEqual(PackResolver.packs(forApp: "com.apple.mail", url: nil, enabledPacks: all).map(\.id), ["me"])
        // A disabled pack never applies.
        var offSoftware = software; offSoftware.enabled = false
        expectEqual(PackResolver.packs(forApp: "com.microsoft.VSCode", url: nil, enabledPacks: [offSoftware, personal]).map(\.id), ["me"])

        // URL matching rules.
        expect(PackResolver.urlMatches("figma.com", "https://figma.com/x"), "bare host matches")
        expect(PackResolver.urlMatches("figma.com", "https://www.figma.com/x"), "www stripped")
        expect(PackResolver.urlMatches("*.atlassian.net", "https://acme.atlassian.net/jira"), "wildcard subdomain")
        expect(!PackResolver.urlMatches("figma.com", "https://notfigma.com/x"), "not a false suffix match")
        expect(PackResolver.urlMatches("salesforce.com/lightning", "https://na1.salesforce.com/lightning/page"), "path prefix")
        expect(!PackResolver.urlMatches("salesforce.com/lightning", "https://salesforce.com/setup"), "wrong path")

        // Dictionary terms rank ahead of pack terms and the cap is honored.
        let merged = PackResolver.mergedTerms(dictionary: ["Aarushi", "cache"], packs: [software], limit: 3)
        expectEqual(merged, ["Aarushi", "cache", "Kubernetes"])  // dedupes "cache", caps at 3

        // Recogniser hints: the user's own terms first, then the packs for
        // this app, and learned words only fill whatever room is left — so a
        // long learned list can never crowd out curated vocabulary.
        expectEqual(
            PackResolver.biasingTerms(manual: ["Aarushi"], packs: [software], learned: ["Cache", "OpenAI", "Sarvam"], limit: 4),
            ["Aarushi", "cache", "Kubernetes", "OpenAI"]
        )
        // Large packs must not starve learned words entirely: a share of the
        // list is kept for them.
        let bigPack = ContextPack(id: "big", name: "Big", terms: (1...80).map { "packterm\($0)" })
        let learnedWords = (1...40).map { "learned\($0)" }
        let hints = PackResolver.biasingTerms(manual: ["Aarushi"], packs: [bigPack], learned: learnedWords, limit: 55)
        expectEqual(hints.count, 55)
        expectEqual(hints.first, "Aarushi")
        expect(hints.filter { $0.hasPrefix("learned") }.count >= 12, "learned words keep a share of the hints")
        expect(hints.filter { $0.hasPrefix("packterm") }.count >= 30, "packs still get most of the room")

        // The catalog is well-formed.
        expect(ContextPackCatalog.builtIn.count >= 6, "several built-in packs")
        expect(ContextPackCatalog.builtIn.allSatisfy { !$0.terms.isEmpty }, "every pack has terms")
    }

    private static func testFrontmatterExtras() {
        expectEqual(MeetingMarkdown.hashtags(in: ["Shipped the #launch and #q3-planning", "more on #launch"]),
                    ["launch", "q3-planning"])
        expectEqual(MeetingMarkdown.hashtags(in: ["no tags here"]), [])
        expectEqual(MeetingMarkdown.provenance(for: .ready), "on-device (Apple Foundation Models)")
        expectEqual(MeetingMarkdown.provenance(for: .transcriptOnly), "transcript only (on-device model unavailable)")
        // Full render carries the new keys.
        var record = MeetingRecord(title: "Launch sync", startedAt: Date())
        record.notes = MeetingNotes(title: "Launch sync", summary: "Shipped #launch", sections: [], decisions: [], actionItems: [], followUps: [])
        let md = MeetingMarkdown.render(record, includeTranscript: false)
        expect(md.contains("kind: meeting"), "kind in frontmatter")
        expect(md.contains("template: standard"), "template in frontmatter")
        expect(md.contains("provenance:"), "provenance in frontmatter")
    }

    private static func testTranscriptCleanup() {
        expectEqual(MeetingTranscriptCleanup.clean("Um, so the the cache is ready"), "So the cache is ready")
        expectEqual(MeetingTranscriptCleanup.clean("I I think uh we should ship"), "I think we should ship")
        expectEqual(MeetingTranscriptCleanup.clean("yeah [inaudible] let's go"), "Yeah let's go")
        expectEqual(MeetingTranscriptCleanup.clean("Um."), "")
        // Backchannel grunts are dropped as whole lines.
        expectEqual(MeetingTranscriptCleanup.clean("Mm-"), "")
        expectEqual(MeetingTranscriptCleanup.clean("Mm. Mm."), "")
        expectEqual(MeetingTranscriptCleanup.clean("Mhm, yeah"), "Yeah")
        // A real word that merely contains a filler substring is untouched.
        expectEqual(MeetingTranscriptCleanup.clean("the summary is humming"), "The summary is humming")
    }

    private static func testPhoneticCorrection() {
        // A small dictionary stub: these are the only "ordinary" words.
        let dict: Set<String> = ["cash", "fresh", "disk", "desk", "we", "use", "the", "and", "a", "in", "flow", "register", "balanced"]
        let isOrdinary: (String) -> Bool = { dict.contains($0.lowercased()) }

        // Similarity + phonetic basics.
        expect(TextSimilarity.similarity("freshdisk", "freshdesk") > 0.85, "one-letter diff is highly similar")
        expect(PhoneticKey.matches("jason", "json"), "jason sounds like json")
        expect(PhoneticKey.matches("sequel", "SQL"), "sequel sounds like SQL")

        // Distinctive-term extraction keeps products/acronyms/names, drops ordinary words.
        let terms = MeetingTerms.distinctive(in: "We use Freshdesk and the MCP for Kubernetes", isOrdinary: isOrdinary)
        expect(terms.contains("Freshdesk"), "inner-caps product kept")
        expect(terms.contains("MCP"), "acronym kept")
        expect(terms.contains("Kubernetes"), "capitalized non-dictionary word kept")
        expect(!terms.contains("We"), "ordinary capitalized word dropped")

        // The whole point: a misheard term maps to the vocabulary with no rule.
        let vocab = ["Freshdesk", "Kubernetes", "Swami", "MCP"]
        expectEqual(MeetingPhoneticCorrector.correct("we use the fresh disk portal", vocabulary: vocab, isOrdinary: isOrdinary),
                    "we use the Freshdesk portal")
        expectEqual(MeetingPhoneticCorrector.correct("deploy on cuber netes", vocabulary: vocab, isOrdinary: isOrdinary),
                    "deploy on Kubernetes")
        // Finance safety: "cache" is NOT in this meeting's vocabulary, so an
        // ordinary "cash" is left alone.
        expectEqual(MeetingPhoneticCorrector.correct("we need the cash in the bank", vocabulary: vocab, isOrdinary: isOrdinary),
                    "we need the cash in the bank")
        // Already-correct terms are untouched.
        expectEqual(MeetingPhoneticCorrector.correct("the MCP and Freshdesk", vocabulary: vocab, isOrdinary: isOrdinary),
                    "the MCP and Freshdesk")

        // Regression (#23, 1.4.1): learned vocabulary must never overwrite a
        // correctly spelled everyday word — not on a shared phonetic key
        // ("my" -> "Ma", "use" -> "USA") and not on a single-edit spelling
        // ("would" -> "Could"). A single ordinary word yields only to a
        // near-identical spelling.
        let learned = ["Ma", "USA", "Could", "Freshdesk"]
        let everyday: Set<String> = ["my", "use", "would", "i", "to", "the", "store", "go", "files", "today"]
        let isEveryday: (String) -> Bool = { everyday.contains($0.lowercased()) }
        expectEqual(MeetingPhoneticCorrector.correct("use my files today", vocabulary: learned, isOrdinary: isEveryday),
                    "use my files today")
        expectEqual(MeetingPhoneticCorrector.correct("i would go to the store", vocabulary: learned, isOrdinary: isEveryday),
                    "i would go to the store")
        // The compound path still fires: two ordinary words that join almost
        // exactly into a real vocabulary term are corrected.
        expectEqual(MeetingPhoneticCorrector.correct("open the fresh disk ticket", vocabulary: learned, isOrdinary: isEveryday),
                    "open the Freshdesk ticket")
    }

    private static func testTermCorrection() {
        // Technical context accumulates across the call, as it does live.
        var hits = Set<String>()
        for line in [
            "why do you need the MCP", "the MCP will help with API usage",
            "we don't want to hammer the fresh disk API", "either way we're getting a backend",
            "keep data in a cash so we don't hit the endpoint",
        ] { hits.formUnion(MeetingTermCorrection.markerHits(in: line)) }
        expect(MeetingTermCorrection.isTechnical(hits: hits), "MCP + API + backend + endpoint marks the call technical")
        let fixed = MeetingTermCorrection.correct("we can maintain a cash through the MCP so we don't hammer the fresh disk API")
        expect(fixed.contains("cache"), "cash -> cache in a technical call")
        expect(!fixed.contains(" cash "), "no stray 'cash' remains")
        expect(fixed.contains("Freshdesk"), "fresh disk -> Freshdesk")
        // Whole-word only: 'cashier' and 'cash flow statement' are untouched.
        expectEqual(MeetingTermCorrection.correct("the cashier balanced the register"), "the cashier balanced the register")
        // Non-technical text stays itself; the gate is the caller's job, but a
        // finance sentence shouldn't trip the technical threshold.
        let financeLine = "we need the cash in the bank account by Friday for payroll"
        expect(!MeetingTermCorrection.isTechnical(hits: MeetingTermCorrection.markerHits(in: financeLine)),
               "a finance sentence is not technical, so cash stays cash")
    }

    private static func testSpeakerClusters() {
        var clusters = SpeakerClusters()
        // Two distinct 4-d voices; repeats of each must land on the same id.
        let a: [Float] = [1, 0, 0, 0]
        let b: [Float] = [0, 1, 0, 0]
        let idA = clusters.assign(a, duration: 3)
        let idB = clusters.assign(b, duration: 3)
        expect(idA != idB, "Orthogonal embeddings are different speakers")
        // A near-copy of A (small perturbation) rejoins A, not a third speaker.
        expectEqual(clusters.assign([0.98, 0.02, 0, 0], duration: 2), idA)
        expectEqual(clusters.assign(b, duration: 2), idB)
        // Cosine distance basics.
        let unitA = SpeakerClusters.l2Normalized([3, 0, 0, 0])
        expectEqual(unitA[0], 1)
        expect(SpeakerClusters.cosineDistance([1, 0], [1, 0]) < 0.0001, "Identical vectors have ~0 distance")
        expect(SpeakerClusters.cosineDistance([1, 0], [0, 1]) > 0.99, "Orthogonal vectors have ~1 distance")
    }

    private static func testParticipantNameFilter() {
        let raw = [
            "Priya Shah", "Mute", "Alex Chen (you)", "Share screen", "Priya Shah",
            "12:34", "5 participants", "→ Back", "bob@acme.com", "Dana", "Pin Harshil", "Raise hand",
        ]
        let names = ParticipantNameFilter.clean(raw)
        expectEqual(names, ["Priya Shah", "Alex Chen", "Dana"])
        // Individual rules.
        expectEqual(ParticipantNameFilter.normalize("  Swami R.  "), "Swami R.")
        expect(ParticipantNameFilter.normalize("Unmute") == nil, "Control words are dropped")
        expect(ParticipantNameFilter.normalize("Meeting details:") == nil, "Trailing-colon labels are dropped")
        expect(ParticipantNameFilter.normalize("Room 4") == nil, "Strings with digits are dropped")
        expect(ParticipantNameFilter.normalize("x") == nil, "One-character strings are dropped")
    }

    private static func testCoverageBuckets() {
        var state = MeetingRollingState()
        state.topics = [
            MeetingTopic(title: "Kickoff", points: ["intro"], startSeconds: 60),
            MeetingTopic(title: "Design review", points: ["api shape"], startSeconds: 1200),
            MeetingTopic(title: "Launch plan", points: ["ship friday"], startSeconds: 2300),
        ]
        state.decisions = ["Ship Friday"]
        let text = state.coverageText(duration: 40 * 60)  // 2400s -> 3 segments
        expect(text.contains("EARLY"), "Coverage view labels the early segment")
        expect(text.contains("MIDDLE"), "Coverage view labels the middle segment")
        expect(text.contains("LATE"), "Coverage view labels the late segment")
        // The late topic must survive into the view, not get dropped for early ones.
        expect(text.contains("Launch plan"), "A late topic appears in the coverage view")
        expect(text.contains("DECISIONS"), "Decisions still render after the segments")
        // A single topic has no arc to bucket: fall back to the flat digest.
        var solo = MeetingRollingState()
        solo.topics = [MeetingTopic(title: "Only thing", points: ["x"], startSeconds: 30)]
        expectEqual(solo.coverageText(duration: 40 * 60), solo.promptText)
    }

    private static func testDiarizationHarness() {
        // Speaker-key round-trip keeps the two track spaces from colliding.
        expectEqual(DiarSpeakerKey(track: .system, id: "S0").encoded, "R_S0")
        expectEqual(DiarSpeakerKey(track: .mic, id: "S0").encoded, "M_S0")
        expectEqual(DiarSpeakerKey(encoded: "R_S1").track, .system)
        expectEqual(DiarSpeakerKey(encoded: "M_S2").id, "S2")
        expectEqual(DiarSpeakerKey(encoded: "plain").track, .single)

        // Merge prefixes both tracks; R_ and M_ never clash, sorted by time.
        let system = DiarResult(
            segments: [DiarSegment(start: 0, end: 3, speaker: "S0"), DiarSegment(start: 3, end: 6, speaker: "S1")],
            speakingTimes: ["S0": 3, "S1": 3], embeddings: nil)
        let mic = DiarResult(
            segments: [DiarSegment(start: 1, end: 2, speaker: "S0")],
            speakingTimes: ["S0": 1], embeddings: nil)
        let merged = MeetingDiarizer.mergeDualTrack(system: system, mic: mic)
        expectEqual(merged.segments.map(\.speaker), ["R_S0", "M_S0", "R_S1"])
        expectEqual(Set(merged.speakingTimes.keys), ["R_S0", "R_S1", "M_S0"])

        // Shift moves only the timeline.
        let shifted = MeetingDiarizer.shiftSegments(mic, by: 10)
        expectEqual(shifted.segments.first?.start, 11)
        expectEqual(shifted.speakingTimes["S0"], 1)

        // Overlap assignment, with the bounded nearest-gap fallback.
        let them = [
            MeetingSegment(speaker: .them, start: 0.2, end: 2.8, text: "a"),  // overlaps S0
            MeetingSegment(speaker: .them, start: 3.1, end: 5.9, text: "b"),  // overlaps S1
            MeetingSegment(speaker: .them, start: 6.5, end: 7.0, text: "c"),  // no overlap, gap 0.5 -> S1
            MeetingSegment(speaker: .them, start: 30.0, end: 31.0, text: "d"), // gap > 2s -> unlabelled
        ]
        let assigned = MeetingDiarizer.assign(them, diarization: MeetingDiarizer.prefixed(system, track: .system))
        expectEqual(assigned.map(\.speakerLabel), ["R_S0", "R_S1", "R_S1", nil])

        // Dual-track labelling routes them->system, me->mic (never crosses).
        let all = them + [MeetingSegment(speaker: .me, start: 1.0, end: 1.9, text: "me")]
        let labelled = MeetingDiarizer.label(all, system: system, mic: mic)
        let meSeg = labelled.first { $0.speaker == .me }
        expectEqual(meSeg?.speakerLabel, "M_S0")

        // Consecutive same-speaker turns merge within the gap, break across it.
        let blocks = MeetingDiarizer.mergeConsecutive([
            MeetingSegment(speaker: .them, start: 0, end: 2, text: "one", speakerLabel: "R_S0"),
            MeetingSegment(speaker: .them, start: 3, end: 4, text: "two", speakerLabel: "R_S0"),
            MeetingSegment(speaker: .them, start: 4, end: 5, text: "three", speakerLabel: "R_S1"),
        ])
        expectEqual(blocks.count, 2)
        expectEqual(blocks.first?.text, "one two")

        // Multi-speaker gate: one dominant voice is not multi; two real voices are.
        expect(!MeetingDiarizer.isMultiSpeaker(["S0": 60, "S1": 2]), "A 2s blip must not make the room multi-speaker")
        expect(MeetingDiarizer.isMultiSpeaker(["S0": 30, "S1": 12]), "Two voices over 5s each are multi-speaker")

        // Name acceptance needs both a close match and a margin over the runner-up.
        expectEqual(MeetingDiarizer.acceptedName(candidates: [("Priya", 0.30), ("Sam", 0.50)], fallback: "R_S0"), "Priya")
        expectEqual(MeetingDiarizer.acceptedName(candidates: [("Priya", 0.30), ("Sam", 0.33)], fallback: "R_S0"), "R_S0")
        expectEqual(MeetingDiarizer.acceptedName(candidates: [("Priya", 0.60)], fallback: "R_S0"), "R_S0")

        // Roster pre-match assigns by speaking time only when counts line up.
        let premapped = MeetingDiarizer.preMatchRoster(
            mapping: ["R_S0": "R_S0", "R_S1": "R_S1"],
            speakingTimes: ["R_S0": 10, "R_S1": 40],
            roster: ["Alex", "Dana"])
        expectEqual(premapped["R_S1"], "Alex")  // busiest speaker gets the first roster name
        expectEqual(premapped["R_S0"], "Dana")
        let unchanged = MeetingDiarizer.preMatchRoster(
            mapping: ["R_S0": "R_S0"], speakingTimes: [:], roster: ["Alex", "Dana"])
        expectEqual(unchanged["R_S0"], "R_S0")  // count mismatch -> no guess

        // Friendly default labels.
        expectEqual(MeetingDiarizer.displayName(for: "M_S0", dominantMicKey: "M_S0"), "You")
        expectEqual(MeetingDiarizer.displayName(for: "M_S1", dominantMicKey: "M_S0"), "In-room 2")
        expectEqual(MeetingDiarizer.displayName(for: "R_S2", dominantMicKey: "M_S0"), "Speaker 3")
    }

    private static func testCallDebouncer() {
        var debouncer = CallDebouncer(startAfter: 3, endAfter: 2)
        expectEqual(debouncer.update(detected: ["zoom"]).started, [])
        expectEqual(debouncer.update(detected: []).started, [], file: #fileID, line: #line)
        // A blip that stops before the threshold never starts a call.
        for _ in 0..<2 { _ = debouncer.update(detected: ["zoom"]) }
        expectEqual(debouncer.update(detected: ["zoom"]).started, ["zoom"])
        expectEqual(debouncer.active, ["zoom"])
        // A one-poll gap (switching mics) doesn't end it; two do.
        expectEqual(debouncer.update(detected: []).ended, [])
        expectEqual(debouncer.update(detected: ["zoom"]).ended, [])
        expectEqual(debouncer.update(detected: []).ended, [])
        expectEqual(debouncer.update(detected: []).ended, ["zoom"])
        expectEqual(debouncer.active, [])
        // Two apps are tracked independently.
        var both = CallDebouncer(startAfter: 1, endAfter: 1)
        expectEqual(both.update(detected: ["zoom", "teams"]).started, ["teams", "zoom"])
        expectEqual(both.update(detected: ["zoom"]).ended, ["teams"])
    }

    private static func testAutoStartDecision() {
        func decide(enabled: Bool = true, idle: Bool = true, excluded: Bool = false, auto: Bool = true, browser: Bool = false, link: Bool = false) -> MeetingAutoStartDecision {
            MeetingAutoStartDecision.decide(notesEnabled: enabled, idle: idle, appExcluded: excluded, autoStart: auto, isBrowser: browser, calendarHasMeetingLink: link)
        }
        expectEqual(decide(), .record)
        expectEqual(decide(browser: true), .ask)
        expectEqual(decide(browser: true, link: true), .record)
        expectEqual(decide(auto: false), .ask)
        expectEqual(decide(enabled: false), .ignore)
        expectEqual(decide(idle: false), .ignore)
        expectEqual(decide(excluded: true), .ignore)
    }

    private static func testMeetingCorrection() {
        var record = MeetingRecord(title: "Sync with Pre", startedAt: Date())
        record.segments = [seg(.them, 1, 3, "Pre fixed both bugs. Present the demo."), seg(.me, 4, 5, "Thanks pre.")]
        record.notes = MeetingNotes(title: "Sync with Pre", summary: "Pre fixed the bugs.", sections: [MeetingNotesSection(heading: "QA", bullets: ["Pre fixed both"])],
                                    decisions: [], actionItems: [MeetingActionItem(task: "Ship the fix", owner: "Pre")], followUps: [])
        record.rollingState.actionItems = [MeetingActionItem(task: "Ask Pre", owner: nil)]
        let fixed = MeetingCorrection.apply(heard: "Pre", correct: "Priya", to: record)
        expectEqual(fixed.title, "Sync with Priya")
        expectEqual(fixed.segments.map(\.text), ["Priya fixed both bugs. Present the demo.", "Thanks Priya."])
        expectEqual(fixed.notes?.summary, "Priya fixed the bugs.")
        expectEqual(fixed.notes?.sections.first?.bullets, ["Priya fixed both"])
        expectEqual(fixed.notes?.actionItems.first?.owner, "Priya")
        expectEqual(fixed.rollingState.actionItems.first?.task, "Ask Priya")
        expectEqual(MeetingCorrection.apply(heard: " ", correct: "Priya", to: record), record)
    }

    private static func testNonDecisionsAndBullets() {
        expectEqual(MeetingNotesCleanup.decisions(["Beta ships Friday if regression is clean", "Let's not decide today.", "Decided not to decide on pricing", "Revisit this later", "Use Postgres"]),
                    ["Beta ships Friday if regression is clean", "Use Postgres"])
        expectEqual(MeetingNotesCleanup.cleanedBullet("Pull churn numbers by tier (owner: Dana)."), "Pull churn numbers by tier.")
    }

    private static func testActionItemNormalization() {
        func normalize(_ task: String, _ owner: String?) -> MeetingActionItem {
            MeetingNotesCleanup.normalizedActionItem(MeetingActionItem(task: task, owner: owner))
        }
        expectEqual(normalize("Fix QA bugs (owner: Priya)", nil), MeetingActionItem(task: "Fix QA bugs", owner: "Priya"))
        expectEqual(normalize("Dana, can you pull churn numbers by tier next week?", "Dana"), MeetingActionItem(task: "Pull churn numbers by tier next week", owner: "Dana"))
        expectEqual(normalize("Marcus: run the regression pass.", "Marcus"), MeetingActionItem(task: "Run the regression pass", owner: "Marcus"))
        expectEqual(normalize("Review the blog post by Wednesday", "You"), MeetingActionItem(task: "Review the blog post by Wednesday", owner: "You"))
    }

    private static func testUserNoteAttribution() {
        let mine = "beta friday?\npricing - starter tier concerns\nok"
        expect(MeetingNotesCleanup.isFromUserNotes("The beta ships Friday if regression is clean", userNotes: mine), "Lines built on the user's notes are theirs")
        expect(MeetingNotesCleanup.isFromUserNotes("Concerns that a starter tier cannibalizes Pro", userNotes: mine), "Overlap with a note line counts")
        expect(!MeetingNotesCleanup.isFromUserNotes("Marketing blog post is ready for review", userNotes: mine), "Unrelated AI lines are not the user's")
        expect(!MeetingNotesCleanup.isFromUserNotes("Okay, moving on", userNotes: mine), "One-word notes like 'ok' never claim a line")
    }

    private static func testLibraryIndexFiles() {
        var record = MeetingRecord(title: "Pricing | review", startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        record.endedAt = record.startedAt.addingTimeInterval(1_800)
        record.attendees = ["Dana", "Priya"]
        record.markdownPath = "2027/01 January/2027-01-15 0800 Pricing review.md"
        record.notes = MeetingNotes(title: "Pricing review", summary: "Deferred the starter tier.", sections: [],
                                    decisions: ["Wait for churn data"],
                                    actionItems: [MeetingActionItem(task: "Pull churn numbers", owner: "Dana")], followUps: [])
        let json = MeetingLibraryIndex.json([record])
        for needle in ["\"duration_minutes\" : 30", "\"action_items\"", "\"owner\" : \"Dana\"", "\"path\" : \"2027/01 January/2027-01-15 0800 Pricing review.md\""] {
            expect(json.contains(needle), "index.json is missing \(needle)")
        }
        let index = MeetingLibraryIndex.indexMarkdown([record])
        expect(index.contains("[Pricing / review](<2027/01 January/2027-01-15 0800 Pricing review.md>)"), "index.md must link with escaped pipes")
        expect(MeetingLibraryIndex.actionItemsMarkdown([record]).contains("- [ ] Pull churn numbers — Dana"), "action-items.md must list tasks")
        let people = MeetingLibraryIndex.peopleMarkdown([record])
        expect(people.contains("## Dana") && people.contains("## Priya"), "people.md must list each attendee")
        let markdown = MeetingMarkdown.render(record)
        expect(markdown.contains("id: \(record.id.uuidString)") && markdown.contains("action_items:\n  - task: \"Pull churn numbers\"\n    owner: \"Dana\""),
               "Front matter must carry id and structured action items")
    }

    private static func meeting(_ title: String, daysAgo: Double, attendees: [String] = [], transcript: [String] = [], summary: String? = nil, series: String? = nil, now: Date) -> MeetingRecord {
        var record = MeetingRecord(title: title, startedAt: now.addingTimeInterval(-daysAgo * 86_400))
        record.attendees = attendees
        record.seriesKey = series
        record.segments = transcript.enumerated().map { seg(.them, Double($0.offset * 10), Double($0.offset * 10 + 5), $0.element) }
        if let summary {
            record.notes = MeetingNotes(title: title, summary: summary, sections: [], decisions: [], actionItems: [], followUps: [])
        }
        return record
    }

    private static func testRetrievalRanking() {
        let now = Date()
        let pricing = meeting("Pricing review", daysAgo: 10, transcript: ["The starter tier should be nine dollars."], now: now)
        let standup = meeting("Daily standup", daysAgo: 1, transcript: ["Deploys are green."], now: now)
        let oneOnOne = meeting("Weekly sync", daysAgo: 3, attendees: ["Priya Shah"], transcript: ["Priya wants the pricing data."], now: now)
        let ranked = MeetingRetrieval.rank([standup, oneOnOne, pricing], question: "What did we decide about pricing?", now: now)
        expectEqual(ranked.map(\.title), ["Pricing review", "Weekly sync"])
        expectEqual(MeetingRetrieval.rank([standup, oneOnOne, pricing], question: "What did Priya say?", now: now).first?.title, "Weekly sync")
        expectEqual(MeetingRetrieval.rank([pricing, standup], question: "what happened?", now: now).first?.title, "Daily standup")
        expect(MeetingRetrieval.terms(in: "What did we decide about the pricing?") == ["pricing"], "Question words must not count as topics")
    }

    private static func testRetrievalDateWindow() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 15))!
        let yesterday = MeetingRetrieval.dateWindow(for: "what happened yesterday?", now: now, calendar: calendar)
        expectEqual(yesterday?.start, calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        expect(MeetingRetrieval.dateWindow(for: "pricing decisions", now: now, calendar: calendar) == nil, "No date words, no window")
    }

    private static func testRetrievalContextBlock() {
        let now = Date()
        let record = meeting("Pricing review", daysAgo: 1, attendees: ["Dana"], transcript: ["Hello all.", "The starter tier should be nine dollars.", "Weather is nice."], summary: "Debated a starter tier.", now: now)
        let block = MeetingRetrieval.contextBlock(for: record, terms: ["starter"], maxCharacters: 2_000)
        expect(block.contains("SUMMARY: Debated a starter tier."), "Context must include the summary")
        expect(block.contains("starter tier should be nine dollars"), "Context must include matching transcript lines")
        expect(!block.contains("Weather is nice"), "Context must skip unrelated transcript lines")
        expect(MeetingRetrieval.contextBlock(for: record, terms: ["starter"], maxCharacters: 40).count <= 41, "Context must respect the size cap")
    }

    private static func testPreviousInSeries() {
        let now = Date()
        let older = meeting("Weekly sync", daysAgo: 14, summary: "Old.", series: "title:weekly sync", now: now)
        let last = meeting("Weekly sync", daysAgo: 7, summary: "Last week.", series: "title:weekly sync", now: now)
        let other = meeting("Other", daysAgo: 2, summary: "Other.", series: "title:other", now: now)
        expectEqual(MeetingRetrieval.previousInSeries(of: "title:weekly sync", before: now, in: [older, last, other])?.notes?.summary, "Last week.")
        expect(MeetingRetrieval.previousInSeries(of: nil, before: now, in: [older]) == nil, "No series, no brief")
    }

    private static func testLegacyRecordDecodes() {
        let json = #"{"title":"Old","startedAt":"2026-01-01T10:00:00Z","segments":[{"id":"7B4D7E2A-0C1B-4B7A-9F00-000000000001","speaker":"them","start":1,"end":2,"text":"Hi"}]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let record = try? decoder.decode(MeetingRecord.self, from: Data(json.utf8)) else {
            return expect(false, "A record saved before newer fields existed must still decode")
        }
        expectEqual(record.titleSource, .generic)
        expectEqual(record.template, .standard)
        expectEqual(record.segments.count, 1)
        expectEqual(record.status, .ready)
    }

    private static func testTemplateSuggestion() {
        expectEqual(MeetingTemplate.suggested(forTitle: "Eng daily standup"), .standup)
        expectEqual(MeetingTemplate.suggested(forTitle: "Kuber <> Sam"), .oneOnOne)
        expectEqual(MeetingTemplate.suggested(forTitle: "Acme product demo"), .sales)
        expectEqual(MeetingTemplate.suggested(forTitle: "Q4 retro"), .retro)
        expectEqual(MeetingTemplate.suggested(forTitle: "Weekly launch sync"), .standard)
        expect(MeetingTitleSource.generic.isReplaceable && MeetingTitleSource.ai.isReplaceable, "Generic and AI titles are replaceable")
        expect(!MeetingTitleSource.calendar.isReplaceable && !MeetingTitleSource.user.isReplaceable, "Calendar and user titles are kept")
    }

    private static func testEchoRemoval() {
        let segments = [
            seg(.them, 10, 14, "We should move the launch to next Thursday afternoon."),
            seg(.me, 10.4, 14.2, "move the launch to next Thursday afternoon"),
            seg(.me, 15, 16, "Sounds good."),
            seg(.me, 40, 44, "I think the launch should move to Thursday too."),
        ]
        let kept = MeetingTranscript.removingEchoes(segments)
        expectEqual(kept.map(\.text), [
            "We should move the launch to next Thursday afternoon.",
            "Sounds good.",
            "I think the launch should move to Thursday too.",
        ])

        // Garbled echoes from a real run through laptop speakers.
        let garbled = [
            seg(.them, 8.4, 12, "I think we should ship it on Thursday as a beta."),
            seg(.me, 8.4, 11, "I think we should. Ag. data."),
            seg(.them, 14.4, 22, "Thursday beta, Kuber will write the release notes, and Priya will test the auto detection on Zoom and Google Meet before Wednesday."),
            seg(.me, 16.5, 21, "I'm freeing to test the auto detection on something, people need before Wednesday."),
            seg(.me, 17, 17.6, "Teacher."),
            seg(.me, 23, 24, "Yes."),
        ]
        expectEqual(MeetingTranscript.removingEchoes(garbled).filter { $0.speaker == .me }.map(\.text), ["Yes."])
    }

    private static func testOwnerGroundingAndListHeadings() {
        let grounded = MeetingNotesCleanup.groundedOwners(
            [MeetingActionItem(task: "Run QA", owner: "Marcus"), MeetingActionItem(task: "Ship", owner: "Alex Smith"),
             MeetingActionItem(task: "Review", owner: "You")],
            transcript: "[00:10] Them: Marcus will run it.",
            knownNames: ["You"]
        )
        expectEqual(grounded.map(\.owner), ["Marcus", nil, "You"])
        expect(MeetingNotesCleanup.isListHeading("Decisions and Action Items"), "List headings must be detected")
        expect(!MeetingNotesCleanup.isListHeading("Pricing"), "Topic headings must be kept")
    }

    private static func testActionItemsDedupe() {
        let items = MeetingNotesCleanup.dedupedActionItems([
            MeetingActionItem(task: "Marcus runs regression", owner: "Marcus"),
            MeetingActionItem(task: "Run regression pass", owner: "Marcus"),
            MeetingActionItem(task: "Pull churn numbers by tier", owner: nil),
            MeetingActionItem(task: "Pull churn numbers by tier for next week", owner: "Dana"),
            MeetingActionItem(task: "Review the blog post", owner: "You"),
            MeetingActionItem(task: "Review the pricing page", owner: "Sam"),
        ])
        expectEqual(items.map(\.task), ["Marcus runs regression", "Pull churn numbers by tier", "Review the blog post", "Review the pricing page"])
        expectEqual(items[1].owner, "Dana")
    }

    private static func testStringsDedupe() {
        expectEqual(
            MeetingNotesCleanup.dedupedStrings(["Beta ships Friday", "beta ships friday if regression is clean", " ", "Starter tier at $9"]),
            ["Beta ships Friday", "Starter tier at $9"]
        )
    }

    private static func seg(_ speaker: MeetingSpeaker, _ start: TimeInterval, _ end: TimeInterval, _ text: String) -> MeetingSegment {
        MeetingSegment(speaker: speaker, start: start, end: end, text: text)
    }

    private static func testMergeOrdersAndJoinsSameSpeaker() {
        let merged = MeetingTranscript.merged([
            seg(.them, 5, 7, "Can you hear me?"),
            seg(.me, 0, 2, "Hi."),
            seg(.me, 2.5, 4, "Let's start."),
            seg(.them, 7.5, 9, "Great."),
            seg(.me, 20, 21, "  "),
        ])
        expectEqual(merged.map(\.text), ["Hi. Let's start.", "Can you hear me? Great."])
        expectEqual(merged.map(\.speaker), [.me, .them])
        expectEqual(merged.first?.end, 4)
        expectEqual(MeetingTranscript.render([seg(.them, 65, 70, "Ship Friday?")]), "[01:05] Them: Ship Friday?")
    }

    private static func testTimestampFormatting() {
        expectEqual(MeetingTranscript.timestamp(0), "00:00")
        expectEqual(MeetingTranscript.timestamp(247.9), "04:07")
        expectEqual(MeetingTranscript.timestamp(3729), "1:02:09")
    }

    private static func testChunkerWaitsForEnoughSpeech() {
        let pending = [seg(.me, 0, 5, "Quick hello."), seg(.them, 6, 10, "Hi there.")]
        expect(MeetingChunker.nextChunk(pending: pending, budgetTokens: 1500) == nil,
               "A few seconds of speech must not trigger a model call")
        let longer = pending + [seg(.them, 160, 165, "So, the roadmap.")]
        expectEqual(MeetingChunker.nextChunk(pending: longer, budgetTokens: 1500)?.segments.count, 3)
    }

    private static func testChunkerRespectsTokenBudget() {
        let line = String(repeating: "word ", count: 40)
        let pending = (0..<50).map { seg(.them, Double($0) * 4, Double($0) * 4 + 3, line) }
        guard let chunk = MeetingChunker.nextChunk(pending: pending, budgetTokens: 400) else {
            return expect(false, "A full budget of speech must produce a chunk")
        }
        expect(MeetingTokenEstimate.conservative(chunk.text) <= 400 + chunk.segments.count,
               "Chunk text must stay within the token budget")
        expect(chunk.segments.count < pending.count, "Overflow must be left for the next chunk")
        expectEqual(chunk.endTime, chunk.segments.last?.end)
    }

    private static func testChunkerForceFlushesTail() {
        let pending = [seg(.me, 0, 3, "Thanks all, bye.")]
        expectEqual(MeetingChunker.nextChunk(pending: pending, budgetTokens: 1500, force: true)?.segments.count, 1)
        expect(MeetingChunker.nextChunk(pending: [], budgetTokens: 1500, force: true) == nil,
               "Nothing pending means nothing to flush")
    }

    private static func testRelativePathIsChronological() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 14, minute: 30))!
        expectEqual(
            MeetingOrganizer.relativePath(title: "Weekly Sync", startedAt: date, calendar: calendar),
            "2026/12 December/2026-12-01 1430 Weekly Sync.md"
        )
    }

    private static func testFilenameSanitization() {
        expectEqual(MeetingOrganizer.sanitizedFilename("Q4: plan/review?  "), "Q4 plan review")
        expectEqual(MeetingOrganizer.sanitizedFilename("  ...  "), "Meeting")
        expectEqual(MeetingOrganizer.sanitizedFilename(String(repeating: "a", count: 200)).count, 80)
    }

    private static func testSeriesKeyIgnoresDates() {
        expectEqual(MeetingOrganizer.seriesKey(title: "Weekly Sync 12/1", calendarSeriesID: nil),
                    MeetingOrganizer.seriesKey(title: "weekly sync (Dec 8)", calendarSeriesID: nil))
        expectEqual(MeetingOrganizer.seriesKey(title: "Anything", calendarSeriesID: "ABC"), "cal:ABC")
        expect(MeetingOrganizer.seriesKey(title: "Zoom Meeting", calendarSeriesID: nil) == nil,
               "Generic titles must not glue unrelated meetings into one series")
    }

    private static func testMarkdownHasFrontMatterNotesAndTranscript() {
        var record = MeetingRecord(title: "Launch \"Beta\"", startedAt: Date(timeIntervalSince1970: 0))
        record.endedAt = Date(timeIntervalSince1970: 1800)
        record.sourceApp = "Zoom"
        record.attendees = ["Sam", "Priya"]
        record.userNotes = "ship friday?"
        record.segments = [seg(.them, 1, 3, "We ship Friday."), seg(.me, 4, 5, "Agreed.")]
        record.notes = MeetingNotes(
            title: "Launch Beta",
            summary: "Agreed to ship the beta on Friday.",
            sections: [MeetingNotesSection(heading: "Timeline", bullets: ["Beta ships Friday"])],
            decisions: ["Ship Friday"],
            actionItems: [MeetingActionItem(task: "Write release notes", owner: "Sam"), MeetingActionItem(task: "Tell support", owner: nil)],
            followUps: []
        )
        let markdown = MeetingMarkdown.render(record)
        for needle in [
            "title: \"Launch \\\"Beta\\\"\"", "duration_minutes: 30", "app: \"Zoom\"", "attendees: [\"Sam\", \"Priya\"]",
            "# Launch \"Beta\"", "## Timeline", "- Beta ships Friday", "## Decisions",
            "- [ ] Write release notes — Sam", "- [ ] Tell support\n", "## My notes\nship friday?",
            "**[00:01] Them:** We ship Friday.", "**[00:04] You:** Agreed.",
        ] {
            expect(markdown.contains(needle), "Markdown is missing: \(needle)")
        }
        expect(!markdown.contains("## Follow-ups"), "Empty sections must be omitted")
    }

    private static func testMarkdownFallsBackToRollingState() {
        var record = MeetingRecord(title: "Sync", startedAt: Date())
        record.rollingState.topics = [MeetingTopic(title: "Hiring", points: ["Two offers out"], startSeconds: 60)]
        record.rollingState.openQuestions = ["Budget for Q1?"]
        let markdown = MeetingMarkdown.render(record)
        expect(markdown.contains("## Hiring\n- Two offers out"), "Rolling topics must render when final notes are missing")
        expect(markdown.contains("## Open questions\n- Budget for Q1?"), "Open questions must render")
    }

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            print("MeetingLogicTests failure: \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #fileID, line: UInt = #line) {
        if actual != expected {
            print("MeetingLogicTests failure at \(file):\(line): expected \(expected), got \(actual)")
            exit(1)
        }
    }
}
