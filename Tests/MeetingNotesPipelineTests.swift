import Foundation

/// Map → store → reduce meeting notes: windowing, grounding, retries,
/// relabelling, live notes, and the reduce step, with a scripted model.
enum MeetingNotesPipelineTests {
    static func run() {
        testWindowsCutAtTurnBoundaries()
        testWindowsRespectBudgetWithoutCuttingLines()
        testLiveWindowWaitsForEnoughSpeech()
        testOversizedLineIsSplitWithoutLosingWords()
        testWindowsCoverEverything()
        testHalvesCoverWindow()
        testMembershipAssignsLateLines()
        testChangeRatioIgnoresLabels()
        testGroundingFindsSupportingLine()
        testGroundingRejectsUnsupportedAndInventedNames()
        testDecisionRules()
        testQuestionRules()
        testOwnerRules()
        testTaskRules()
        testPointRules()
        testAppNamesAreNeverTopics()
        testGroundedDraftUsesTranscriptTimesAndLabels()
        testTextRepliesParse()
        testTextFinalDraftParses()
        testFailedWindowIsRetriedAsHalvesThenStored()
        testInvalidReplyIsRetriedStrict()
        testShortWindowSkipsModel()
        testEmptyReplyForLongWindowIsRetried()
        testPendingNeverSkipsSpeech()
        testCompleteRemapsFailedAndChangedWindows()
        testCompleteRelabelsUnchangedWindows()
        testLiveNotesGroupByTopic()
        testIssueReportsFailedWindows()
        testReduceShrinksEvenlyAndTerminates()
        testFinalNotesGroundAndDedupe()
        testBuildNotesFallsBackWhenFinalPassFails()
        testBuildNotesWithNothingNotable()
        testWindowRecordsDecodeTolerantly()
        testCorrectionFixesWindowNotes()
        testMarkdownShowsNotesIssue()
    }

    // MARK: Windowing

    private static func testWindowsCutAtTurnBoundaries() {
        // You talks 0–100 s, Them 100–200 s, You again after.
        var segments: [MeetingSegment] = []
        for i in 0..<10 { segments.append(seg(.me, Double(i) * 10, Double(i) * 10 + 9, "We looked at the dashboard numbers again.")) }
        for i in 10..<20 { segments.append(seg(.them, Double(i) * 10, Double(i) * 10 + 9, "The export job is still slow on large files.")) }
        for i in 20..<26 { segments.append(seg(.me, Double(i) * 10, Double(i) * 10 + 9, "Then we can retry it tonight.")) }
        guard let window = MeetingWindowPlanner.nextWindow(pending: segments, budgetTokens: 5_000, force: false, label: label) else {
            return expect(false, "Three minutes of speech must make a window")
        }
        // 180 s is reached mid-way through Them's turn; the window runs to the
        // end of that turn instead of cutting it.
        expectEqual(window.segments.count, 20)
        expectEqual(window.segments.last?.speaker, .them)
        expectEqual(window.end, 199)
    }

    private static func testWindowsRespectBudgetWithoutCuttingLines() {
        let text = String(repeating: "invoice ", count: 30).trimmingCharacters(in: .whitespaces)
        let segments = (0..<30).map { seg($0 % 2 == 0 ? .me : .them, Double($0) * 3, Double($0) * 3 + 2, text) }
        guard let window = MeetingWindowPlanner.nextWindow(pending: segments, budgetTokens: 600, force: false, label: label) else {
            return expect(false, "A full budget must make a window even before three minutes")
        }
        let rendered = window.segments.map { MeetingWindowPlanner.line($0, label: label) }.joined(separator: "\n")
        expect(MeetingTokenEstimate.conservative(rendered) <= 600 + window.segments.count, "The window must fit its budget")
        expect(window.segments.allSatisfy { $0.text == text }, "No line may be cut")
        expect(window.segments.count < segments.count, "Overflow waits for the next window")
    }

    private static func testLiveWindowWaitsForEnoughSpeech() {
        let segments = [seg(.me, 0, 5, "Quick hello to everyone here."), seg(.them, 6, 20, "Hi, the roadmap review starts now.")]
        expect(MeetingWindowPlanner.nextWindow(pending: segments, budgetTokens: 1_500, force: false, label: label) == nil,
               "Twenty seconds of speech is not a window yet")
        expectEqual(MeetingWindowPlanner.nextWindow(pending: segments, budgetTokens: 1_500, force: true, label: label)?.segments.count, 2)
        expect(MeetingWindowPlanner.nextWindow(pending: [], budgetTokens: 1_500, force: true, label: label) == nil, "Nothing pending, no window")
    }

    private static func testOversizedLineIsSplitWithoutLosingWords() {
        let sentences = (0..<40).map { "Sentence number \($0) talks about the migration plan." }
        let long = seg(.them, 0, 400, sentences.joined(separator: " "))
        let pieces = MeetingWindowPlanner.fitted([long], maxTokens: 200, label: label)
        expect(pieces.count > 1, "A line longer than the budget is split")
        expectEqual(pieces.map(\.text).joined(separator: " "), long.text)
        expect(pieces.allSatisfy { $0.text.hasSuffix(".") }, "Splits fall between sentences")
        expectEqual(pieces.first?.start, 0)
        expectEqual(pieces.last?.end, 400)
        expect(zip(pieces, pieces.dropFirst()).allSatisfy { $0.start <= $1.start }, "Pieces stay in time order")
    }

    private static func testWindowsCoverEverything() {
        let segments = (0..<120).map { seg($0 % 3 == 0 ? .me : .them, Double($0) * 6, Double($0) * 6 + 5, "Line \($0) about the quarterly budget review.") }
        let windows = MeetingWindowPlanner.windows(segments, budgetTokens: 800, label: label)
        expectEqual(windows.flatMap(\.segments).map(\.id), segments.map(\.id))
        expect(windows.count >= 4, "Twelve minutes make several windows")
    }

    private static func testHalvesCoverWindow() {
        let segments = (0..<8).map { seg($0 < 3 ? .me : .them, Double($0) * 10, Double($0) * 10 + 9, "Point \($0) on the hiring plan.") }
        guard let (left, right) = MeetingWindowPlanner.halves(.init(segments: segments), label: label) else {
            return expect(false, "Eight lines can be halved")
        }
        expectEqual((left.segments + right.segments).map(\.id), segments.map(\.id))
        // The turn boundary (after line 3) is nearest the middle.
        expectEqual(left.segments.count, 3)
        expect(MeetingWindowPlanner.halves(.init(segments: [segments[0]]), label: label) == nil, "One line can't be halved")
    }

    private static func testMembershipAssignsLateLines() {
        let windows: [(start: TimeInterval, end: TimeInterval)] = [(0, 180), (185, 360)]
        let segments = [
            seg(.me, 10, 12, "a"), seg(.them, 182, 184, "late line between windows"),
            seg(.me, 200, 210, "b"), seg(.them, 400, 410, "tail"),
        ]
        let (perWindow, tail) = MeetingWindowPlanner.membership(windows: windows, segments: segments)
        expectEqual(perWindow[0].map(\.text), ["a", "late line between windows"])
        expectEqual(perWindow[1].map(\.text), ["b"])
        expectEqual(tail.map(\.text), ["tail"])
    }

    private static func testChangeRatioIgnoresLabels() {
        let old = "[00:01] Them: The export job is slow on large files.\n[00:09] You: Let's retry it tonight."
        let relabelled = "[00:01] Speaker 2: The export job is slow on large files.\n[00:09] You: Let's retry it tonight."
        expectEqual(MeetingWindowPlanner.changeRatio(old: old, new: relabelled), 0)
        let corrected = "[00:01] Them: The export job is slow on large files.\n[00:09] You: Let's retry the cache tonight."
        expect(MeetingWindowPlanner.changeRatio(old: old, new: corrected) < MeetingNotesPipeline.materialChange, "One fixed word is not material")
        let rewritten = "[00:01] Them: Totally different words appear here now.\n[00:09] You: Nothing in common whatsoever."
        expect(MeetingWindowPlanner.changeRatio(old: old, new: rewritten) > MeetingNotesPipeline.materialChange, "New words are material")
    }

    // MARK: Grounding

    private static let sampleLines = MeetingGrounding.parse("""
    [00:05] You: Morning, can everyone hear me?
    [00:20] Speaker 2: The nightly export failed again because the storage quota ran out.
    [01:10] You: Okay, I'll raise the quota and rerun the export after lunch.
    [02:05] Speaker 3: Should we move the archive to the cheaper storage tier?
    [02:40] Speaker 2: Not sure yet, we need the cost numbers first.
    [03:00] You: Then we agreed: we go with weekly exports instead of nightly ones.
    """)

    private static func testGroundingFindsSupportingLine() {
        let support = MeetingGrounding.support("The nightly export failed because the storage quota ran out", in: sampleLines)
        expect(support.isSupported, "A faithful paraphrase is supported")
        expectEqual(support.bestLine.map { sampleLines[$0].seconds }, 20)
        // Inflections still match ("exports"/"export", "raising"/"raise").
        expect(MeetingGrounding.support("Raising the quota and rerunning exports", in: sampleLines).isSupported, "Inflections match")
    }

    private static func testGroundingRejectsUnsupportedAndInventedNames() {
        expect(!MeetingGrounding.support("Marketing launched a new pricing campaign", in: sampleLines).isSupported,
               "Something nobody said has no support")
        expect(!MeetingGrounding.support("Export", in: sampleLines).isSupported, "A one-word fragment is never supported")
        expectEqual(MeetingGrounding.unsupportedNames("The quota issue blocks the Falcon project", in: sampleLines, allowed: []), ["Falcon"])
        expectEqual(MeetingGrounding.unsupportedNames("Speaker 2 reported the export failure", in: sampleLines, allowed: []), [])
        expectEqual(MeetingGrounding.unsupportedNames("Dana owns the quota change", in: sampleLines, allowed: ["Dana"]), [])
        expectEqual(MeetingGrounding.unsupportedNames("Weekly Exports replace Nightly runs", in: sampleLines, allowed: []), [])
    }

    private static func testDecisionRules() {
        let settled = [sampleLines[5]]
        expect(MeetingNoteRules.isDecision("Switch from nightly to weekly exports", support: settled), "Agreed choice is a decision")
        expect(!MeetingNoteRules.isDecision("Consider moving the archive to cheaper storage", support: [sampleLines[3]]), "An option is not a decision")
        expect(!MeetingNoteRules.isDecision("Raise the quota", support: [sampleLines[1]]), "No choice language, no decision")
        expect(!MeetingNoteRules.isDecision("Should exports run weekly?", support: settled), "A question is not a decision")
        expect(!MeetingNoteRules.isDecision("Let's not decide on storage today", support: settled), "Deferral is not a decision")
    }

    private static func testQuestionRules() {
        let raised = [sampleLines[3], sampleLines[4]]
        expect(MeetingNoteRules.isOpenQuestion("Should the archive move to the cheaper storage tier?", support: raised), "A raised, unanswered question stays")
        expect(!MeetingNoteRules.isOpenQuestion("How to prioritize tasks.", support: raised), "Generic filler goes")
        expect(!MeetingNoteRules.isOpenQuestion("So mostly that.", support: raised), "A fragment goes")
        expect(!MeetingNoteRules.isOpenQuestion("What is the plan for the export job?", support: [sampleLines[1]]), "Generic process question goes")
        expect(!MeetingNoteRules.isOpenQuestion("Will the quota be raised after lunch today", support: [sampleLines[2]]),
               "Not raised as a question in the transcript")
        expect(!MeetingNoteRules.isOpenQuestion("How will the cheaper storage tier affect the archive?", support: raised),
               "A speculative question the model made up goes")
    }

    private static func testOwnerRules() {
        let speakers = ["You", "Speaker 2", "Speaker 3"]
        // A first-person commitment belongs to whoever said it.
        expectEqual(MeetingNoteRules.owner(modelOwner: "Speaker 2", supportLine: sampleLines[2], speakers: speakers, allowed: speakers), "You")
        // A request goes to the other person when only two are talking...
        let request = MeetingGrounding.Line(seconds: 5, speaker: "You", text: "Could you send the revised contract by Friday?")
        expectEqual(MeetingNoteRules.owner(modelOwner: "You", supportLine: request, speakers: ["You", "Dana"], allowed: ["You", "Dana"]), "Dana")
        // ...and stays unassigned in a group when the model just echoed the asker.
        expectEqual(MeetingNoteRules.owner(modelOwner: "You", supportLine: request, speakers: speakers, allowed: speakers), nil)
        // Owners outside the allowed list (an email, an app, a channel) become unassigned.
        let neutral = MeetingGrounding.Line(seconds: 9, speaker: "Speaker 3", text: "The vendor review is due next week.")
        expectEqual(MeetingNoteRules.owner(modelOwner: "ops-alerts", supportLine: neutral, speakers: speakers, allowed: speakers), nil)
        expectEqual(MeetingNoteRules.owner(modelOwner: "unassigned", supportLine: neutral, speakers: speakers, allowed: speakers), nil)
        expectEqual(MeetingNoteRules.owner(modelOwner: "speaker 3", supportLine: neutral, speakers: speakers, allowed: speakers), "Speaker 3")
        // "Let me know" is a request, not a commitment.
        let ask = MeetingGrounding.Line(seconds: 12, speaker: "You", text: "Let me know when the draft is ready.")
        expectEqual(MeetingNoteRules.owner(modelOwner: nil, supportLine: ask, speakers: ["You", "Dana"], allowed: ["You", "Dana"]), nil)
    }

    private static func testTaskRules() {
        expect(MeetingNoteRules.isTask(support: [sampleLines[2]]), "A commitment supports a task")
        expect(MeetingNoteRules.isTask(support: [MeetingGrounding.Line(seconds: 1, speaker: "You", text: "Could you send the contract?")]), "A request supports a task")
        expect(!MeetingNoteRules.isTask(support: [sampleLines[1]]), "A status report is not a task")
    }

    private static func testPointRules() {
        expect(MeetingNoteRules.isNotePoint("Speaker 2 reported the nightly export failed on quota."), "A short third-person note")
        expect(!MeetingNoteRules.isNotePoint("Okay, I'll raise the quota and rerun the export after lunch."), "A copied first-person line")
        expect(!MeetingNoteRules.isNotePoint(String(repeating: "export quota ", count: 16)), "A run-on copy")
    }

    private static func testAppNamesAreNeverTopics() {
        expectEqual(MeetingNoteRules.unspokenAppNames(in: "Chrome team sync", lines: sampleLines, sourceApp: "Google Chrome"), ["Chrome", "Google Chrome"].filter { MeetingNoteRules.containsWord("Chrome team sync", $0) })
        expectEqual(MeetingNoteRules.unspokenAppNames(in: "Export quota", lines: sampleLines, sourceApp: "Zoom"), [])
        expectEqual(MeetingNoteRules.strippingAppNames("Chrome sync on export quotas", sourceApp: nil), "Sync on export quotas")
        expectEqual(MeetingNoteRules.strippingAppNames("Weekly exports — Zoom", sourceApp: "Zoom"), "Weekly exports")
        // A browser the speakers actually talk about is fine.
        let spoken = MeetingGrounding.parse("[00:01] You: The page breaks in Safari but not elsewhere.")
        expectEqual(MeetingNoteRules.unspokenAppNames(in: "Page breaks in Safari", lines: spoken, sourceApp: nil), [])
    }

    private static func testGroundedDraftUsesTranscriptTimesAndLabels() {
        let source = sampleLines.map { "[\(MeetingTranscript.timestamp($0.seconds))] \($0.speaker): \($0.text)" }.joined(separator: "\n")
        let window = MeetingWindowNotes(start: 5, end: 190, state: .failed, attempts: 1, sourceText: source)
        let request = MeetingWindowRequest(transcript: source, start: 5, end: 190, speakers: ["You", "Speaker 2", "Speaker 3"],
                                           owners: ["You", "Speaker 2", "Speaker 3"], earlierTopics: [], strict: false)
        let draft = MeetingWindowDraft(
            points: [
                .init(topic: "Export failures", speaker: "You", text: "The nightly export failed because the storage quota ran out."),
                .init(topic: "Export failures", speaker: "You", text: "The nightly export failed because the storage quota ran out."),
                .init(topic: "Chrome", speaker: "Speaker 3", text: "The archive could move to the cheaper storage tier."),
                .init(topic: "Pricing", speaker: "Speaker 2", text: "Marketing launched a new pricing campaign."),
                .init(topic: "Quota", speaker: "You", text: "Okay, I'll raise the quota and rerun the export after lunch."),
            ],
            decisions: [.init(text: "Run exports weekly instead of nightly", speaker: nil),
                        .init(text: "Raise the storage quota", speaker: nil)],
            tasks: [.init(text: "Raise the storage quota and rerun the export", speaker: "Speaker 2"),
                    .init(text: "Fix the nightly export storage quota", speaker: "Speaker 2")],
            questions: [.init(text: "Should the archive move to the cheaper storage tier?", speaker: nil),
                        .init(text: "How to prioritize tasks.", speaker: nil)]
        )
        let notes = MeetingNotesPipeline.grounded(draft, window: window, request: request, context: MeetingNotesContext())
        expectEqual(notes.state, .mapped)
        // The invented point and the copied first-person line are gone; the
        // misattributed one moves to the person who said it; the app-name
        // topic is replaced.
        expectEqual(notes.points.map(\.text), ["The nightly export failed because the storage quota ran out.",
                                               "The archive could move to the cheaper storage tier."])
        expectEqual(notes.points.map(\.speaker), ["Speaker 2", "Speaker 3"])
        expectEqual(notes.points.map(\.seconds), [20, 125])
        expectEqual(notes.points.map(\.topic), ["Export failures", "Export failures"])
        // The task goes to the person who committed to it, at their line; a
        // status report recast as a task is dropped.
        expectEqual(notes.tasks.map(\.speaker), ["You"])
        expectEqual(notes.tasks.map(\.seconds), [70])
        // Only the settled choice is a decision; the task echo is dropped.
        expectEqual(notes.decisions.map(\.text), ["Run exports weekly instead of nightly"])
        expectEqual(notes.questions.map(\.text), ["Should the archive move to the cheaper storage tier?"])
    }

    private static func testTextRepliesParse() {
        let reply = """
        POINT | Speaker 2 | Export job | Nightly export failed on the storage quota
        - POINT | Somebody | Archive | Archive could move to a cheaper tier
        POINT | You | Raised the quota already
        TASK | you | Raise the storage quota
        TASK | ops-alerts | Page the on-call engineer
        DECISION | Run exports weekly
        QUESTION | Should the archive move to the cheaper tier?
        Here are the notes you asked for.
        POINT | Speaker 3 | Hiring | One
        POINT | Speaker 3 | Hiring | Two
        POINT | Speaker 3 | Hiring | Three
        POINT | Speaker 3 | Hiring | Four
        """
        let draft = MeetingWindowDraft.parse(reply, speakers: ["You", "Speaker 2", "Speaker 3"], owners: ["You", "Speaker 2", "Speaker 3"])
        expectEqual(draft.points.count, 5)
        expectEqual(draft.points[0], .init(topic: "Export job", speaker: "Speaker 2", text: "Nightly export failed on the storage quota"))
        expectEqual(draft.points[1].speaker, nil)
        expectEqual(draft.points[2], .init(topic: "", speaker: "You", text: "Raised the quota already"))
        expectEqual(draft.tasks, [.init(text: "Raise the storage quota", speaker: "You"), .init(text: "Page the on-call engineer", speaker: nil)])
        expectEqual(draft.decisions.map(\.text), ["Run exports weekly"])
        expectEqual(draft.questions.map(\.text), ["Should the archive move to the cheaper tier?"])
        // The model often writes "KIND: text" instead of bars.
        let colons = MeetingWindowDraft.parse("DECISION: Run exports weekly\n\nTASK: Raise the storage quota\nPOINT: Speaker 2 | Export job | Export failed on quota",
                                              speakers: ["Speaker 2"], owners: ["Speaker 2"])
        expectEqual(colons.decisions.map(\.text), ["Run exports weekly"])
        expectEqual(colons.tasks, [.init(text: "Raise the storage quota", speaker: nil)])
        expectEqual(colons.points, [.init(topic: "Export job", speaker: "Speaker 2", text: "Export failed on quota")])
        // ...or bold kinds with commas.
        let commas = MeetingWindowDraft.parse("""
        **POINT**, Speaker 2, Export job, The export failed, again, on quota
        **DECISION**, Speaker 2, Run exports weekly
        **TASK**, Speaker 2, Raise the storage quota
        """, speakers: ["Speaker 2"], owners: ["Speaker 2"])
        expectEqual(commas.points, [.init(topic: "Export job", speaker: "Speaker 2", text: "The export failed, again, on quota")])
        expectEqual(commas.decisions.map(\.text), ["Run exports weekly"])
        expectEqual(commas.tasks, [.init(text: "Raise the storage quota", speaker: "Speaker 2")])
    }

    private static func testTextFinalDraftParses() {
        let reply = """
        TITLE: Export quota review
        SUMMARY: The team looked at the failing nightly export. They moved it to weekly.
        ## Export job
        - Nightly export failed on the storage quota
        * Quota will be raised after lunch

        ## Storage
        - Archive may move to a cheaper tier
        """
        let draft = MeetingNotesPipeline.FinalDraft.parse(reply)
        expectEqual(draft.title, "Export quota review")
        expectEqual(draft.summary, "The team looked at the failing nightly export. They moved it to weekly.")
        expectEqual(draft.sections, [
            MeetingNotesSection(heading: "Export job", bullets: ["Nightly export failed on the storage quota", "Quota will be raised after lunch"]),
            MeetingNotesSection(heading: "Storage", bullets: ["Archive may move to a cheaper tier"]),
        ])
    }

    // MARK: Map with retries

    private static func testFailedWindowIsRetriedAsHalvesThenStored() {
        let segments = conversation(count: 30)
        let window = MeetingWindowPlanner.Window(segments: segments)
        // The first call fails; the left half works; the right half fails,
        // and so do both of its quarters.
        let mapper = ScriptedMapper([.fail, .echo, .fail, .fail, .fail])
        let notes = blocking { await MeetingNotesPipeline.summarize(window, context: MeetingNotesContext(), earlierTopics: [], mapper: mapper) }
        expectEqual(notes.map(\.state), [.mapped, .failed, .failed])
        expectEqual(mapper.requests.map(\.strict), [false, true, true, true, true])
        expectEqual(notes.first?.start, segments.first?.start)
        expectEqual(notes.last?.end, segments.last?.end)
        expect(!(notes.first?.points.isEmpty ?? true), "The half that worked keeps its points")
        expectEqual(notes.last?.attempts, 3)
        expect(!(notes.last?.sourceText.isEmpty ?? true), "A failed window keeps its text for the retry")
        // Together the records cover the window line for line.
        let covered = notes.flatMap { MeetingGrounding.parse($0.sourceText) }.count
        expectEqual(covered, MeetingGrounding.parse(MeetingWindowPlanner.render(segments, label: label)).count)

        // A stretch that fails whole but works in quarters is fully recovered.
        let recovering = ScriptedMapper([.fail, .fail, .echo, .echo, .echo])
        let recovered = blocking { await MeetingNotesPipeline.summarize(window, context: MeetingNotesContext(), earlierTopics: [], mapper: recovering) }
        expectEqual(recovered.map(\.state), [.mapped, .mapped, .mapped])
    }

    private static func testInvalidReplyIsRetriedStrict() {
        let window = MeetingWindowPlanner.Window(segments: [seg(.them, 0, 30, "The vendor contract renews in March and the price goes up by ten percent.")])
        // Two lines, none supported: a misread, not an empty window.
        let mapper = ScriptedMapper([.invented, .echo])
        let notes = blocking { await MeetingNotesPipeline.summarize(window, context: MeetingNotesContext(), earlierTopics: [], mapper: mapper) }
        expectEqual(notes.map(\.state), [.mapped])
        expectEqual(mapper.requests.map(\.strict), [false, true])
    }

    private static func testEmptyReplyForLongWindowIsRetried() {
        let window = MeetingWindowPlanner.Window(segments: conversation(count: 30))
        // Nothing at all from a stretch full of speech is a misread: split
        // and retry. Empty strict replies are then believed.
        let mapper = ScriptedMapper([.empty, .echo, .empty])
        let notes = blocking { await MeetingNotesPipeline.summarize(window, context: MeetingNotesContext(), earlierTopics: [], mapper: mapper) }
        expectEqual(notes.map(\.state), [.mapped, .mapped])
        expectEqual(mapper.requests.map(\.strict), [false, true, true])
    }

    private static func testShortWindowSkipsModel() {
        let window = MeetingWindowPlanner.Window(segments: [seg(.me, 0, 3, "Thanks all, bye.")])
        let mapper = ScriptedMapper([.fail])
        let notes = blocking { await MeetingNotesPipeline.summarize(window, context: MeetingNotesContext(), earlierTopics: [], mapper: mapper) }
        expectEqual(notes.map(\.state), [.mapped])
        expect(mapper.requests.isEmpty, "A sign-off doesn't cost a model call")
    }

    private static func testPendingNeverSkipsSpeech() {
        var record = MeetingRecord(title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
        record.segments = conversation(count: 40)
        let first = MeetingWindowPlanner.nextWindow(pending: MeetingNotesPipeline.pendingSegments(record, elapsed: 1_000),
                                                    budgetTokens: 1_500, force: false, label: label)!
        // Even a failed window advances the cursor only past what it stores.
        record.noteWindows = [MeetingWindowNotes(start: first.start, end: first.end, state: .failed, attempts: 2, sourceText: "x")]
        let pending = MeetingNotesPipeline.pendingSegments(record, elapsed: 1_000)
        expectEqual(pending.first?.id, record.segments[first.segments.count].id)
        // Live, the newest seconds are held back.
        let live = MeetingNotesPipeline.pendingSegments(record, elapsed: record.segments.last!.end + 5)
        expect(live.last!.end < record.segments.last!.end, "The newest lines wait for the other track")
    }

    // MARK: Completing after the call

    private static func testCompleteRemapsFailedAndChangedWindows() {
        var record = MeetingRecord(title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
        record.segments = conversation(count: 60)
        let windows = MeetingWindowPlanner.windows(record.segments, budgetTokens: 1_500, label: label)
        expect(windows.count >= 2, "Six minutes make at least two windows")
        let context = MeetingNotesContext()
        record.noteWindows = windows.enumerated().map { index, window in
            let text = MeetingWindowPlanner.render(window.segments, label: context.label)
            return MeetingWindowNotes(start: window.start, end: window.end, state: index == 0 ? .failed : .mapped, attempts: 1, sourceText: text)
        }
        // A correction rewrites most of the second window's words.
        let secondIDs = Set(windows[1].segments.map(\.id))
        record.segments = record.segments.map { segment in
            var segment = segment
            if secondIDs.contains(segment.id) { segment.text = "Completely rewritten sentence with novel vocabulary \(segment.start)." }
            return segment
        }
        // And more speech arrived after the last window.
        let tailStart = (record.segments.last?.end ?? 0) + 5
        record.segments += (0..<6).map { seg(.them, tailStart + Double($0) * 4, tailStart + Double($0) * 4 + 3, "Closing remarks about the release checklist and owners.") }
        let mapper = ScriptedMapper(Array(repeating: .echo, count: 10))
        let completed = blocking { await MeetingNotesPipeline.complete(record, budgetTokens: 1_500, mapper: mapper) }
        expect(completed.allSatisfy { $0.state == .mapped }, "Failed and changed windows are summarised again")
        expect(mapper.requests.count >= 3, "Failed, changed and tail windows each cost a call")
        expectEqual(completed.first?.start, record.segments.first?.start)
        expectEqual(completed.last?.end, record.segments.last?.end)
        expect(completed.contains { $0.sourceText.contains("novel vocabulary") }, "The remap reads the corrected text")
    }

    private static func testCompleteRelabelsUnchangedWindows() {
        var record = MeetingRecord(title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
        record.segments = [
            seg(.me, 0, 8, "Can you send the updated pricing sheet to finance?"),
            seg(.them, 10, 18, "Sure, I'll send the pricing sheet this afternoon."),
            seg(.them, 30, 38, "The pricing sheet has the new regional discounts."),
        ]
        let context = MeetingNotesContext()
        let source = MeetingWindowPlanner.render(record.segments, label: context.label)
        record.noteWindows = [MeetingWindowNotes(
            start: 0, end: 38, state: .mapped, attempts: 1, sourceText: source,
            points: [MeetingNoteLine(text: "Them added regional discounts to the pricing sheet.", speaker: "Them", seconds: 30, topic: "Pricing")],
            tasks: [MeetingNoteLine(text: "Send the pricing sheet to finance", speaker: "Them", seconds: 0)]
        )]
        // Speaker detection splits the remote side after the call.
        record.segments[1].speakerLabel = "Speaker 2"
        record.segments[2].speakerLabel = "Speaker 3"
        let mapper = ScriptedMapper([])
        let completed = blocking { await MeetingNotesPipeline.complete(record, budgetTokens: 1_500, mapper: mapper) }
        expect(mapper.requests.isEmpty, "Relabelling alone needs no model call")
        expectEqual(completed.first?.points.first?.speaker, "Speaker 3")
        expectEqual(completed.first?.points.first?.text, "Speaker 3 added regional discounts to the pricing sheet.")
        // The task supported by the request goes to whoever answered it.
        expectEqual(completed.first?.tasks.first?.speaker, "Speaker 2")
        expect(completed.first?.sourceText.contains("Speaker 2:") ?? false, "The stored text carries the new labels")
    }

    // MARK: Live notes and issues

    private static func testLiveNotesGroupByTopic() {
        let windows = [
            MeetingWindowNotes(start: 0, end: 180, state: .mapped, attempts: 1, sourceText: "",
                               points: [MeetingNoteLine(text: "Export failed overnight", speaker: "Them", seconds: 20, topic: "Export job"),
                                        MeetingNoteLine(text: "Quota is the cause", speaker: "Them", seconds: 50, topic: "Export job")],
                               tasks: [MeetingNoteLine(text: "Raise the storage quota", speaker: "You", seconds: 70)]),
            MeetingWindowNotes(start: 185, end: 360, state: .mapped, attempts: 1, sourceText: "",
                               points: [MeetingNoteLine(text: "Hiring plan needs two roles", speaker: "You", seconds: 200, topic: "Hiring"),
                                        MeetingNoteLine(text: "Retry is scheduled", speaker: nil, seconds: 300, topic: "export job")],
                               decisions: [MeetingNoteLine(text: "Run exports weekly instead", speaker: "You", seconds: 320)],
                               tasks: [MeetingNoteLine(text: "Raise storage quota", speaker: "You", seconds: 330)]),
            MeetingWindowNotes(start: 365, end: 400, state: .failed, attempts: 2, sourceText: "x"),
        ]
        let state = MeetingNotesPipeline.rollingState(from: windows)
        expectEqual(state.topics.map(\.title), ["Export job", "Hiring"])
        expectEqual(state.topics.first?.points, ["Them: Export failed overnight", "Them: Quota is the cause", "Retry is scheduled"])
        expectEqual(state.topics.map(\.startSeconds), [20, 200])
        expectEqual(state.actionItems, [MeetingActionItem(task: "Raise the storage quota", owner: "You")])
        expectEqual(state.decisions, ["Run exports weekly instead"])
        expectEqual(state.coveredUntil, 400)
    }

    private static func testIssueReportsFailedWindows() {
        expect(MeetingNotesPipeline.issue(for: [MeetingWindowNotes(start: 0, end: 10, state: .mapped, attempts: 1, sourceText: "")]) == nil,
               "No failures, no issue")
        let issue = MeetingNotesPipeline.issue(for: [MeetingWindowNotes(start: 600, end: 790, state: .failed, attempts: 3, sourceText: "")])
        expect(issue?.contains("10:00–13:10") ?? false, "The issue names the missing stretch")
    }

    // MARK: Reduce

    private static func testReduceShrinksEvenlyAndTerminates() {
        var blocks: [MeetingNotesPipeline.DigestBlock] = []
        for index in 0..<12 {
            let base = Double(index) * 180
            var points: [MeetingNoteLine] = []
            for n in 0..<5 {
                points.append(MeetingNoteLine(text: "Point \(n) of part \(index) about the platform migration timeline",
                                              speaker: "You", seconds: base + Double(n) * 30, topic: "Migration"))
            }
            blocks.append(MeetingNotesPipeline.DigestBlock(start: base, end: base + 175, points: points))
        }
        let calls = ResultBox<Int>()
        calls.value = 0
        let reduced: [MeetingNotesPipeline.DigestBlock] = blocking {
            await MeetingNotesPipeline.reduce(blocks, budgetTokens: 900) { group in
                calls.value! += 1
                // Keep the first point of each block in the batch.
                let firsts = group.compactMap { $0.points.first }
                return MeetingNotesPipeline.DigestBlock(start: group.first!.start, end: group.last!.end, points: firsts)
            }
        }
        let text = reduced.map { $0.text }.joined(separator: "\n")
        expect(MeetingTokenEstimate.conservative(text) + 12 * reduced.count <= 900, "The reduced digest fits the budget")
        expect(calls.value! > 0, "Batches are condensed by the model")
        expectEqual(reduced.first?.start, 0)
        expectEqual(reduced.last?.end, 11 * 180 + 175)
        // Every part of the call is still represented.
        let parts = Set(reduced.flatMap { $0.points }.map { Int($0.seconds / 180) })
        expectEqual(parts.count, 12)

        // A condenser that never helps still ends.
        let stubborn: [MeetingNotesPipeline.DigestBlock] = blocking {
            await MeetingNotesPipeline.reduce(blocks, budgetTokens: 400) { _ in nil }
        }
        let stubbornPoints = stubborn.reduce(0) { $0 + $1.points.count }
        expect(stubbornPoints < blocks.count * 5, "Thinning shrinks the digest")
        expect(stubbornPoints >= 1, "Thinning never empties the digest")
    }

    private static func testFinalNotesGroundAndDedupe() {
        let source = sampleLines.map { "[\(MeetingTranscript.timestamp($0.seconds))] \($0.speaker): \($0.text)" }.joined(separator: "\n")
        let window = MeetingWindowNotes(
            start: 5, end: 190, state: .mapped, attempts: 1, sourceText: source,
            decisions: [MeetingNoteLine(text: "Run exports weekly instead of nightly", speaker: "You", seconds: 180)],
            tasks: [MeetingNoteLine(text: "Raise the storage quota", speaker: "You", seconds: 70)],
            questions: [MeetingNoteLine(text: "Should the archive move to the cheaper storage tier?", speaker: "Speaker 3", seconds: 125)]
        )
        let draft = MeetingNotesPipeline.FinalDraft(
            title: "Chrome export quota review",
            summary: "The nightly export failed because the storage quota ran out. Marketing launched a pricing campaign.",
            sections: [
                MeetingNotesSection(heading: "Export job", bullets: ["The nightly export failed because the storage quota ran out",
                                                                     "The design team shipped a new logo"]),
                MeetingNotesSection(heading: "Action items", bullets: ["Raise the storage quota"]),
            ]
        )
        let notes = MeetingNotesPipeline.notes(from: draft, windows: [window], fallbackTitle: "Call", context: MeetingNotesContext(sourceApp: "Google Chrome"))
        expectEqual(notes.title, "Export quota review")
        expectEqual(notes.summary, "The nightly export failed because the storage quota ran out.")
        expectEqual(notes.sections.map(\.heading), ["Export job"])
        expectEqual(notes.sections.first?.bullets, ["The nightly export failed because the storage quota ran out"])
        expectEqual(notes.decisions, ["Run exports weekly instead of nightly"])
        expectEqual(notes.actionItems, [MeetingActionItem(task: "Raise the storage quota", owner: "You")])
        expectEqual(notes.followUps, ["Should the archive move to the cheaper storage tier?"])
    }

    private static func testBuildNotesFallsBackWhenFinalPassFails() {
        var record = MeetingRecord(title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
        record.endedAt = Date(timeIntervalSince1970: 400)
        record.segments = conversation(count: 60)
        let mapper = ScriptedMapper(Array(repeating: .echo, count: 10))
        let built = blocking {
            await MeetingNotesPipeline.buildNotes(record, mapper: mapper, reducer: ScriptedReducer(final: nil),
                                                  windowBudget: 1_500, digestBudget: 1_800)
        }
        expectEqual(built.status, .ready)
        expect(!(built.notes?.sections.isEmpty ?? true), "Notes taken during the call survive a failed final pass")
        expect(built.notesIssue?.contains("couldn't be written") ?? false, "The failure is reported")
        expect(!built.noteWindows.isEmpty, "Window records are stored on the meeting")

        let good = blocking {
            await MeetingNotesPipeline.buildNotes(record, mapper: ScriptedMapper(Array(repeating: .echo, count: 10)),
                                                  reducer: ScriptedReducer(final: .init(title: "Release checklist", summary: "", sections: [])),
                                                  windowBudget: 1_500, digestBudget: 1_800)
        }
        expectEqual(good.notes?.title, "Release checklist")
        expect(good.notesIssue == nil, "A clean run has no issue")
    }

    private static func testBuildNotesWithNothingNotable() {
        var record = MeetingRecord(title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
        record.segments = [seg(.me, 0, 3, "Hello?"), seg(.them, 4, 6, "Hi, bye.")]
        let built = blocking {
            await MeetingNotesPipeline.buildNotes(record, mapper: ScriptedMapper([]), reducer: ScriptedReducer(final: nil),
                                                  windowBudget: 1_500, digestBudget: 1_800)
        }
        expectEqual(built.status, .ready)
        expect(built.notes == nil, "No notes are made up for an empty call")
        expect(built.notesIssue != nil, "The reader is told why there are no notes")
    }

    // MARK: Storage

    private static func testWindowRecordsDecodeTolerantly() {
        let json = #"{"title":"Old","startedAt":"2026-01-01T10:00:00Z","noteWindows":[{"start":0,"end":5,"points":[{"text":"A point","seconds":2}]}]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let record = try? decoder.decode(MeetingRecord.self, from: Data(json.utf8)) else {
            return expect(false, "A window record with missing fields must decode")
        }
        expectEqual(record.noteWindows.first?.points.first?.text, "A point")
        expectEqual(record.noteWindows.first?.state, .failed)
        expect(record.notesIssue == nil, "No issue unless one was saved")

        var saved = MeetingRecord(title: "New", startedAt: Date(timeIntervalSince1970: 0))
        saved.noteWindows = [MeetingWindowNotes(start: 0, end: 9, state: .mapped, attempts: 1, sourceText: "[00:00] You: Hi.",
                                                points: [MeetingNoteLine(text: "p", speaker: "You", seconds: 0, topic: "t")])]
        saved.notesIssue = "Notes are incomplete"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let roundTrip = (try? encoder.encode(saved)).flatMap { try? decoder.decode(MeetingRecord.self, from: $0) }
        expectEqual(roundTrip?.noteWindows, saved.noteWindows)
        expectEqual(roundTrip?.notesIssue, saved.notesIssue)
    }

    private static func testCorrectionFixesWindowNotes() {
        var record = MeetingRecord(title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
        record.noteWindows = [MeetingWindowNotes(start: 0, end: 9, state: .mapped, attempts: 1, sourceText: "[00:00] You: The fresh disk queue is full.",
                                                 points: [MeetingNoteLine(text: "The fresh disk queue is full", speaker: "You", seconds: 0, topic: "Fresh disk")])]
        let fixed = MeetingCorrection.apply(heard: "fresh disk", correct: "helpdesk", to: record)
        expectEqual(fixed.noteWindows.first?.points.first?.text, "The helpdesk queue is full")
        expectEqual(fixed.noteWindows.first?.points.first?.topic, "helpdesk")
        expect(fixed.noteWindows.first?.sourceText.contains("helpdesk") ?? false, "The source text is corrected too")
    }

    private static func testMarkdownShowsNotesIssue() {
        var record = MeetingRecord(title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
        record.notes = MeetingNotes(title: "Sync", summary: "", sections: [], decisions: [], actionItems: [], followUps: [])
        record.notesIssue = "Notes are incomplete: one part of the call couldn't be summarised."
        expect(MeetingMarkdown.render(record).contains("> Notes are incomplete"), "The Markdown says the notes are incomplete")
        record.notesIssue = nil
        expect(!MeetingMarkdown.render(record).contains("> "), "No issue, no note")
    }

    // MARK: Helpers

    private static func label(_ segment: MeetingSegment) -> String {
        segment.speakerLabel ?? (segment.speaker == .me ? "You" : "Them")
    }

    private static func seg(_ speaker: MeetingSpeaker, _ start: TimeInterval, _ end: TimeInterval, _ text: String) -> MeetingSegment {
        MeetingSegment(speaker: speaker, start: start, end: end, text: text)
    }

    /// Alternating speakers talking about ordinary project topics.
    private static func conversation(count: Int) -> [MeetingSegment] {
        let lines = [
            "The release checklist still has three open items for the billing service.",
            "I'll update the checklist and send it around this afternoon.",
            "We should double check the database migration before the release.",
            "The migration ran fine on staging yesterday with no errors.",
            "Customers asked for the export button on the reports page.",
        ]
        return (0..<count).map { index in
            seg(index % 2 == 0 ? .me : .them, Double(index) * 6, Double(index) * 6 + 5, lines[index % lines.count])
        }
    }

    /// Runs async pipeline code from the synchronous test runner.
    private static func blocking<T>(_ body: @escaping () async -> T) -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await body()
            done.signal()
        }
        done.wait()
        return box.value!
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var value: T?
    }

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition {
            print("FAIL MeetingNotesPipelineTests:\(line): \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected {
            print("FAIL MeetingNotesPipelineTests:\(line): expected \(expected), got \(actual)")
            exit(1)
        }
    }
}

/// A model stand-in that follows a script, one step per call.
private final class ScriptedMapper: MeetingWindowMapping, @unchecked Sendable {
    enum Step {
        /// Throws, like a refusal or a decoding failure.
        case fail
        /// Returns one point quoting the window's first line (always grounded).
        case echo
        /// Returns lines nothing in the transcript supports.
        case invented
        /// Returns nothing at all.
        case empty
    }

    private let lock = NSLock()
    private var steps: [Step]
    private(set) var requests: [MeetingWindowRequest] = []

    init(_ steps: [Step]) { self.steps = steps }

    func mapWindow(_ request: MeetingWindowRequest) async throws -> MeetingWindowDraft {
        let step: Step = lock.withLock {
            requests.append(request)
            return steps.isEmpty ? Step.fail : steps.removeFirst()
        }
        switch step {
        case .fail:
            throw CocoaError(.featureUnsupported)
        case .echo:
            let first = MeetingGrounding.parse(request.transcript).first
            return MeetingWindowDraft(points: [.init(topic: "Release", speaker: first?.speaker, text: first?.text ?? "")])
        case .empty:
            return MeetingWindowDraft()
        case .invented:
            return MeetingWindowDraft(points: [.init(topic: "Pricing", speaker: nil, text: "Marketing launched a pricing campaign"),
                                               .init(topic: "Hiring", speaker: nil, text: "Recruiters opened three engineering roles")])
        }
    }
}

private struct ScriptedReducer: MeetingNotesReducing {
    var final: MeetingNotesPipeline.FinalDraft?

    func condense(_ digest: String, speakers: [String], maxPoints: Int) async throws -> [MeetingWindowDraft.Point] { [] }

    func streamFinal(digest: String, userNotes: String, context: MeetingContextInfo) async throws
        -> AsyncThrowingStream<MeetingNotesPipeline.FinalDraft, Error> {
        let final = self.final
        return AsyncThrowingStream { continuation in
            if let final {
                continuation.yield(final)
                continuation.finish()
            } else {
                continuation.finish(throwing: CocoaError(.featureUnsupported))
            }
        }
    }
}
