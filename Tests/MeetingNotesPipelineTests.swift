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
        testGroundingFindsSupportingLine()
        testGroundingRejectsUnsupportedAndInventedNames()
        testDecisionRules()
        testQuestionRules()
        testOwnerRules()
        testAppNamesAreNeverTopics()
        testWindowRecordsDecodeTolerantly()
        testCorrectionFixesWindowNotes()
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

    private static func testAppNamesAreNeverTopics() {
        expectEqual(MeetingNoteRules.unspokenAppNames(in: "Chrome team sync", lines: sampleLines, sourceApp: "Google Chrome"), ["Chrome", "Google Chrome"].filter { MeetingNoteRules.containsWord("Chrome team sync", $0) })
        expectEqual(MeetingNoteRules.unspokenAppNames(in: "Export quota", lines: sampleLines, sourceApp: "Zoom"), [])
        expectEqual(MeetingNoteRules.strippingAppNames("Chrome sync on export quotas", sourceApp: nil), "Sync on export quotas")
        expectEqual(MeetingNoteRules.strippingAppNames("Weekly exports — Zoom", sourceApp: "Zoom"), "Weekly exports")
        // A browser the speakers actually talk about is fine.
        let spoken = MeetingGrounding.parse("[00:01] You: The page breaks in Safari but not elsewhere.")
        expectEqual(MeetingNoteRules.unspokenAppNames(in: "Page breaks in Safari", lines: spoken, sourceApp: nil), [])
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

    // MARK: Helpers

    private static func label(_ segment: MeetingSegment) -> String {
        segment.speakerLabel ?? (segment.speaker == .me ? "You" : "Them")
    }

    private static func seg(_ speaker: MeetingSpeaker, _ start: TimeInterval, _ end: TimeInterval, _ text: String) -> MeetingSegment {
        MeetingSegment(speaker: speaker, start: start, end: end, text: text)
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

