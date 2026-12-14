import Foundation

/// The readable meeting transcript is assembled from two separately
/// recognised tracks. These tests pin down how word timing is kept and how
/// segments become turns a person can read.
enum MeetingTurnBuilderTests {
    static func run() {
        testWordTimingsFromRecogniserRuns()
        testWordTimingsSurviveSaving()
        testEditedTextKeepsItsWordTimes()
        testSameSpeakerSegmentsJoinIntoOneTurn()
        testAPauseEndsATurn()
        testFragmentsDoNotStandAloneAcrossAShortPause()
        testABackchannelDoesNotSplitTheOtherSentence()
        testABackchannelWaitsForTheParagraphAndLeadsIntoTheReply()
        testAnAnswerToAQuestionStaysInPlace()
        testNoiseIsDroppedFromTheReadableTranscript()
        testALongMonologueBecomesTimedParagraphs()
        testRunOnSpeechIsStillBroken()
        testWordTimingsPlaceAnInterjectionBetweenSentences()
        testWordTimingsFindPausesInsideOneResult()
        testOrderingBetweenTracksIsDeterministic()
        testSpeakersOnOneTrackAreKeptApart()
        testEveryReaderGetsTheSameTurns()
        testTimestampsNeverRunBackwards()
        testALeadInDoesNotStretchAParagraphPastTheCap()
        testANoiseAnswerToAQuestionIsKept()
        if !failures.isEmpty {
            fatalError("MeetingTurnBuilderTests: \(failures.count) failed\n" + failures.joined(separator: "\n"))
        }
    }

    // MARK: - Word timing

    private typealias Run = MeetingTurnBuilder.TimedRun

    private static func testWordTimingsFromRecogniserRuns() {
        // One run per word, with the separating space at the front.
        let simple = MeetingTurnBuilder.wordTimings(runs: [
            Run(text: "Ship", start: 10.0, end: 10.3),
            Run(text: " it", start: 10.3, end: 10.5),
            Run(text: " Friday.", start: 10.6, end: 11.2),
        ], segmentStart: 10)
        expectEqual(simple?.words, ["Ship", "it", "Friday."])
        expectEqual(simple?.starts, [0, 0.3, 0.6])
        expectEqual(simple?.ends, [0.3, 0.5, 1.2])

        // A word split over two runs, and an untimed punctuation run.
        let split = MeetingTurnBuilder.wordTimings(runs: [
            Run(text: "Fri", start: 1.0, end: 1.2),
            Run(text: "day", start: 1.2, end: 1.5),
            Run(text: ".", start: nil, end: nil),
            Run(text: " Next", start: 2.0, end: 2.4),
        ], segmentStart: 1)
        expectEqual(split?.words, ["Friday.", "Next"])
        expectEqual(split?.starts, [0, 1.0])
        expectEqual(split?.ends, [0.5, 1.4])

        // Two words in one run share its time evenly.
        let shared = MeetingTurnBuilder.wordTimings(runs: [Run(text: "all right", start: 4, end: 5)], segmentStart: 4)
        expectEqual(shared?.starts, [0, 0.5])
        expectEqual(shared?.ends, [0.5, 1])

        // An untimed word between timed ones fills the gap between them.
        let filled = MeetingTurnBuilder.wordTimings(runs: [
            Run(text: "one", start: 0, end: 0.5),
            Run(text: " two", start: nil, end: nil),
            Run(text: " three", start: 1.0, end: 1.5),
        ], segmentStart: 0)
        expectEqual(filled?.starts, [0, 0.5, 1.0])
        expectEqual(filled?.ends, [0.5, 1.0, 1.5])

        // Offsets are rounded to 10 ms and never negative.
        let rounded = MeetingTurnBuilder.wordTimings(runs: [
            Run(text: "early", start: 2.9, end: 3.123),
            Run(text: " late", start: 3.4567, end: 3.9),
        ], segmentStart: 3)
        expectEqual(rounded?.starts, [0, 0.46])
        expectEqual(rounded?.ends, [0.12, 0.9])

        // No timing at all, or no words, is no timing.
        expect(MeetingTurnBuilder.wordTimings(runs: [Run(text: "Hello", start: nil, end: nil)], segmentStart: 0) == nil,
               "untimed runs give no word timings")
        expect(MeetingTurnBuilder.wordTimings(runs: [Run(text: "  ", start: 0, end: 1)], segmentStart: 0) == nil,
               "blank runs give no word timings")
    }

    private static func testWordTimingsSurviveSaving() {
        // A segment saved before word timing existed still loads.
        let legacy = #"{"id":"6F1C9A2E-1B7D-4C55-9E0A-3D2B1A0F9E8D","speaker":"them","start":1,"end":2,"text":"Hello there."}"#
        let decoded = try? JSONDecoder().decode(MeetingSegment.self, from: Data(legacy.utf8))
        expectEqual(decoded?.text, "Hello there.")
        expect(decoded != nil && decoded?.wordTimings == nil, "a legacy segment decodes without word timings")

        var segment = MeetingSegment(speaker: .me, start: 5, end: 6, text: "Ship it.")
        segment.wordTimings = MeetingWordTimings(words: ["Ship", "it."], starts: [0, 0.4], ends: [0.4, 0.9])
        let data = try? JSONEncoder().encode(segment)
        let roundTripped = data.flatMap { try? JSONDecoder().decode(MeetingSegment.self, from: $0) }
        expectEqual(roundTripped, segment)
        expect(segment.wordTimings?.isUsable == true, "parallel arrays of one length are usable")
        expect(MeetingWordTimings(words: ["a"], starts: [], ends: []).isUsable == false, "mismatched arrays are not")
    }

    private static func testEditedTextKeepsItsWordTimes() {
        // Cleanup dropped a filler and a stutter after the words were timed.
        var cleaned = MeetingSegment(speaker: .them, start: 10, end: 13.2, text: "So the cache is ready now.")
        cleaned.wordTimings = MeetingWordTimings(
            words: ["So", "um", "the", "the", "cache", "is", "ready", "now."],
            starts: [0, 0.5, 1.0, 1.3, 1.6, 2.0, 2.4, 2.8],
            ends: [0.4, 0.9, 1.2, 1.5, 1.9, 2.3, 2.7, 3.2]
        )
        let spans = MeetingTurnBuilder.wordSpans(cleaned)
        expectEqual(spans.count, 6)
        expectEqual(spans.first?.start, 10)
        expect((11.0...11.3).contains(spans[1].start), "'the' keeps one of its own times")
        expectEqual(spans.suffix(4).map { ($0.start * 100).rounded() / 100 }, [11.6, 12.0, 12.4, 12.8])

        // A corrected word has no timed twin: it fills the gap between its
        // neighbours instead of shifting everything after it.
        var corrected = MeetingSegment(speaker: .them, start: 0, end: 2, text: "Ask Dana about it.")
        corrected.wordTimings = MeetingWordTimings(
            words: ["Ask", "Danna", "about", "it."],
            starts: [0, 0.4, 1.0, 1.5], ends: [0.3, 0.9, 1.4, 2.0]
        )
        let fixed = MeetingTurnBuilder.wordSpans(corrected)
        expectEqual(fixed.map(\.start), [0, 0.3, 1.0, 1.5])
        expectEqual(fixed[1].end, 1.0)

        // Without word timing, words share the segment by length.
        let legacy = MeetingTurnBuilder.wordSpans(seg(.me, 0, 9, "aa bb cc"))
        expectEqual(legacy.map(\.start), [0, 3, 6])
        expectEqual(legacy.last?.end, 9)
    }

    private static func testSameSpeakerSegmentsJoinIntoOneTurn() {
        let turns = build([
            seg(.me, 0, 2, "We should move the launch"),
            seg(.me, 2, 4, "to Thursday."),
        ])
        expectEqual(turns.map(\.text), ["We should move the launch to Thursday."])
        expectEqual(turns.first?.start, 0)
        expectEqual(turns.first?.end, 4)
    }

    private static func testAPauseEndsATurn() {
        let first = "The first build failed on the signing step."
        let second = "The second one passed after we rotated the key."
        let paused = build([seg(.them, 0, 4, first), seg(.them, 6.5, 10, second)])
        expectEqual(paused.map(\.text), [first, second])
        expectEqual(paused.map(\.start), [0, 6.5])
        // A breath between sentences is not a pause.
        let breath = build([seg(.them, 0, 4, first), seg(.them, 4.8, 8, second)])
        expectEqual(breath.map(\.text), [first + " " + second])
    }

    private static func testFragmentsDoNotStandAloneAcrossAShortPause() {
        // A short lead-in, then a pause, then the point.
        expectEqual(build([seg(.me, 0, 0.6, "Okay."), seg(.me, 2.5, 6, "So the next item is the budget review.")]).map(\.text),
                    ["Okay. So the next item is the budget review."])
        // A short afterthought after a pause.
        expectEqual(build([seg(.them, 0, 4, "We can ship the beta on Friday then."), seg(.them, 6, 6.5, "Probably.")]).map(\.text),
                    ["We can ship the beta on Friday then. Probably."])
        // A pause in the middle of a sentence is a hesitation.
        expectEqual(build([seg(.them, 0, 3, "The thing we need most is"), seg(.them, 5.5, 7, "a second reviewer for the release.")]).map(\.text),
                    ["The thing we need most is a second reviewer for the release."])
        // A long silence still separates them.
        expectEqual(build([seg(.me, 0, 0.6, "Okay."), seg(.me, 12, 16, "So the next item is the budget review.")]).count, 2)
    }

    private static func testABackchannelDoesNotSplitTheOtherSentence() {
        let turns = build([
            seg(.them, 0, 3, "We should move the launch"),
            seg(.me, 2.5, 3.0, "Yeah."),
            seg(.them, 3, 6, "to Thursday because the vendor is late."),
        ])
        expectEqual(turns.map(\.text), ["We should move the launch to Thursday because the vendor is late.", "Yeah."])
        expectEqual(turns.map(\.speaker), [.them, .me])
    }

    private static func testABackchannelWaitsForTheParagraphAndLeadsIntoTheReply() {
        let turns = build([
            seg(.them, 0, 5, "Here is how the release will work for everyone."),
            seg(.me, 2, 2.4, "Right."),
            seg(.them, 5, 9, "And that is why we picked Thursday."),
            seg(.me, 9.5, 12, "Makes sense. I will update the doc tonight."),
        ])
        expectEqual(turns.map(\.text), [
            "Here is how the release will work for everyone. And that is why we picked Thursday.",
            "Right. Makes sense. I will update the doc tonight.",
        ])
        // The reply is stamped when the user started talking, not when they
        // murmured agreement.
        expectEqual(turns.last?.start, 9.5)
    }

    private static func testAnAnswerToAQuestionStaysInPlace() {
        let turns = build([
            seg(.them, 0, 2, "Can you ship it on Friday?"),
            seg(.me, 2.2, 2.6, "Yes."),
            seg(.them, 2.8, 5, "Great, then I will tell the team."),
        ])
        expectEqual(turns.map(\.text), ["Can you ship it on Friday?", "Yes.", "Great, then I will tell the team."])
    }

    private static func testNoiseIsDroppedFromTheReadableTranscript() {
        let segments = [
            seg(.them, 0, 4, "The vendor confirmed the new date."),
            seg(.me, 4.2, 4.6, "Mm-hmm."),
            seg(.me, 7, 7.4, "Hmm."),
            seg(.them, 12, 15, "So we are good to go."),
            seg(.me, 16, 16.4, "Huh?"),
        ]
        expectEqual(build(segments).map(\.text), ["The vendor confirmed the new date.", "So we are good to go.", "Huh?"])
        // A noise-only sentence inside longer speech goes too.
        expectEqual(build([seg(.me, 0, 4, "Mm. Okay, then I will tell support today. Hmm.")]).map(\.text),
                    ["Okay, then I will tell support today."])
    }

    /// `count` sentences of eight words each, `perSegment` to a segment, ten
    /// seconds a segment, back to back.
    private static func monologue(sentences count: Int, perSegment: Int) -> [MeetingSegment] {
        let sentences = (1...count).map { "Point number \($0) is about the release plan today." }
        return stride(from: 0, to: count, by: perSegment).map { first in
            let start = Double(first / perSegment) * 10
            return seg(.them, start, start + 10, sentences[first..<min(count, first + perSegment)].joined(separator: " "))
        }
    }

    private static func testALongMonologueBecomesTimedParagraphs() {
        let segments = monologue(sentences: 30, perSegment: 5)
        let turns = build(segments)
        expect(turns.count >= 3, "240 words become several paragraphs, got \(turns.count)")
        expect(turns.allSatisfy { words($0.text) <= 90 }, "no paragraph is longer than the cap")
        expect(turns.allSatisfy { $0.text.hasSuffix(".") }, "paragraphs break at sentence ends")
        expectEqual(turns.map(\.text).joined(separator: " "), segments.map(\.text).joined(separator: " "))
        expectEqual(turns.first?.start, 0)
        expect(zip(turns, turns.dropFirst()).allSatisfy { $0.start < $1.start }, "each paragraph has its own, later timestamp")
        expectEqual(Set(turns.map(\.id)).count, turns.count)

        // Backchannels during the monologue don't chop it up: they wait for
        // the end of the turn, repeats collapsed...
        let interrupted = build(segments + [seg(.me, 5, 5.4, "Yeah."), seg(.me, 35, 35.4, "Right."), seg(.me, 52, 52.4, "Yeah.")])
        expectEqual(interrupted.dropLast().map(\.text), turns.map(\.text))
        expectEqual(interrupted.last?.text, "Yeah. Right.")
        expectEqual(interrupted.last?.speaker, .me)
        expect(zip(interrupted, interrupted.dropFirst()).allSatisfy { $0.start <= $1.start }, "timestamps never go backwards")
        // ...and lead into the listener's reply when it follows.
        let answered = build(segments + [seg(.me, 5, 5.4, "Yeah."), seg(.me, 61, 64, "Thanks, that covers everything I needed.")])
        expectEqual(answered.last?.text, "Yeah. Thanks, that covers everything I needed.")
        expectEqual(answered.count, turns.count + 1)
    }

    private static func testRunOnSpeechIsStillBroken() {
        let text = (1...200).map { "word\($0)" }.joined(separator: " ")
        let turns = build([seg(.them, 0, 70, text)])
        expect(turns.count >= 3, "200 unpunctuated words still break, got \(turns.count)")
        expect(turns.allSatisfy { words($0.text) <= 90 }, "no paragraph is longer than the cap")
        expectEqual(turns.map(\.text).joined(separator: " "), text)
    }

    /// Times each word of `text` evenly across `start...end`.
    private static func timed(_ speaker: MeetingSpeaker, _ pieces: [(TimeInterval, TimeInterval, String)]) -> MeetingSegment {
        var words: [String] = [], starts: [Double] = [], ends: [Double] = []
        let origin = pieces.first?.0 ?? 0
        for (start, end, text) in pieces {
            let parts = text.split(separator: " ").map(String.init)
            let step = (end - start) / Double(parts.count)
            for (index, word) in parts.enumerated() {
                words.append(word)
                starts.append(start - origin + step * Double(index))
                ends.append(start - origin + step * Double(index + 1))
            }
        }
        var segment = seg(speaker, origin, pieces.last?.1 ?? origin, words.joined(separator: " "))
        segment.wordTimings = MeetingWordTimings(words: words, starts: starts, ends: ends)
        return segment
    }

    private static func testWordTimingsPlaceAnInterjectionBetweenSentences() {
        let long = timed(.them, [
            (0, 2, "We moved the launch."),
            (2.2, 4.6, "The vendor was late again."),
            (4.8, 7, "Support is ready."),
        ])
        let question = seg(.me, 4.65, 6.5, "Wait, which vendor do you mean?")
        expectEqual(build([long, question]).map(\.text), [
            "We moved the launch. The vendor was late again.",
            "Wait, which vendor do you mean?",
            "Support is ready.",
        ])
        // Without word timing the long result stays whole, as before.
        var legacy = long
        legacy.wordTimings = nil
        expectEqual(build([legacy, question]).map(\.text), [long.text, "Wait, which vendor do you mean?"])
    }

    private static func testWordTimingsFindPausesInsideOneResult() {
        let segment = timed(.them, [
            (0, 2, "First point is done."),
            (7, 11, "Second point needs a decision from the group."),
        ])
        let turns = build([segment])
        expectEqual(turns.map(\.text), ["First point is done.", "Second point needs a decision from the group."])
        expectEqual(turns.map(\.start), [0, 7])
    }

    private static func testOrderingBetweenTracksIsDeterministic() {
        let segments = [
            seg(.them, 5, 6, "Good morning to you."),
            seg(.me, 5, 6, "Hello there everyone."),
            seg(.them, 1, 2, "Can everyone hear me?", label: "Speaker 2"),
            seg(.them, 1, 2, "We are about to start.", label: "Speaker 1"),
        ]
        let turns = build(segments)
        expectEqual(turns.map(\.text), ["We are about to start.", "Can everyone hear me?", "Hello there everyone.", "Good morning to you."])
        expectEqual(build(segments.reversed()).map(\.text), turns.map(\.text))
    }

    private static func testSpeakersOnOneTrackAreKeptApart() {
        let turns = build([
            seg(.them, 0, 3, "The budget is approved for the quarter", label: "Speaker 1"),
            seg(.them, 2.5, 3, "Nice.", label: "Speaker 2"),
            seg(.them, 3, 6, "and hiring starts next month.", label: "Speaker 1"),
        ])
        expectEqual(turns.map(\.text), ["The budget is approved for the quarter and hiring starts next month.", "Nice."])
        expectEqual(turns.map(\.speakerLabel), ["Speaker 1", "Speaker 2"])
    }

    private static func testTimestampsNeverRunBackwards() {
        // An untimed result stays whole, so a long far-side result that
        // started first is shown before a reply said part-way through it,
        // even though its second paragraph's own time is later than the reply.
        let long = (1...12).map { "Point number \($0) is about the release plan today." }.joined(separator: " ")
        let turns = build([seg(.them, 60, 90, long), seg(.me, 65.5, 70, "Can I ask about the vendor plan first?")])
        expectEqual(turns.map(\.speaker), [.them, .them, .me])
        expect(zip(turns, turns.dropFirst()).allSatisfy { $0.start <= $1.start }, "timestamps never go backwards: \(turns.map(\.start))")
    }

    private static func testALeadInDoesNotStretchAParagraphPastTheCap() {
        let long = (1...90).map { "word\($0)" }.joined(separator: " ") + "."
        let turns = build([seg(.them, 0, 2, "Okay. So."), seg(.them, 2, 40, long)])
        expect(turns.allSatisfy { words($0.text) <= 90 }, "no paragraph is longer than the cap: \(turns.map { words($0.text) })")
        expectEqual(turns.map(\.text).joined(separator: " "), "Okay. So. " + long)
    }

    private static func testANoiseAnswerToAQuestionIsKept() {
        let turns = build([
            seg(.them, 0, 2, "Did you send it?"),
            seg(.me, 2.3, 2.8, "Uh-huh."),
            seg(.them, 3.2, 5, "Great, thanks."),
        ])
        expectEqual(turns.map(\.text), ["Did you send it?", "Uh-huh.", "Great, thanks."])
        // Noise that answers nothing is still left out.
        expectEqual(build([seg(.them, 0, 2, "I sent it."), seg(.me, 2.3, 2.8, "Uh-huh.")]).map(\.text), ["I sent it."])
    }

    // MARK: - Readers

    private static func testEveryReaderGetsTheSameTurns() {
        var record = MeetingRecord(title: "Release sync", startedAt: Date(timeIntervalSince1970: 0))
        record.segments = [
            seg(.them, 0, 3, "We should move the launch"),
            seg(.me, 2.5, 3.0, "Yeah."),
            seg(.them, 3, 6, "to Thursday... Because the vendor is late."),
            seg(.me, 6.5, 7, "Mm."),
            seg(.me, 8, 11, "Okay, then I will tell support today."),
        ]
        // The app transcript: one turn per speaker, the noise left out, and
        // the backchannel leading into the user's reply.
        let shown = MeetingTranscript.readable(record.segments)
        expectEqual(shown.map(\.text), [
            "We should move the launch to Thursday... Because the vendor is late.",
            "Yeah. Okay, then I will tell support today.",
        ])
        // The user's pause-punctuation setting applies per turn.
        let restrained = MeetingTranscript.readable(record.segments, punctuation: .noEllipses)
        expectEqual(restrained.first?.text, "We should move the launch to Thursday because the vendor is late.")
        // The stored segments are untouched.
        expectEqual(record.segments.count, 5)

        // The Markdown export and the search context read the same turns.
        let markdown = MeetingMarkdown.render(record, punctuation: .noEllipses)
        expect(markdown.contains("**[00:00] Them:** We should move the launch to Thursday because the vendor is late."),
               "the export shows whole turns")
        expect(markdown.contains("**[00:08] You:** Yeah. Okay, then I will tell support today."), "the reply is one line")
        expect(!markdown.contains("Mm."), "noise is not exported")
        let context = MeetingRetrieval.contextBlock(for: record, terms: ["vendor"], maxCharacters: 2_000)
        expect(context.contains("[00:00] Them: We should move the launch to Thursday... Because the vendor is late."),
               "search context quotes the whole turn")
    }

    // MARK: - Helpers

    private static func seg(_ speaker: MeetingSpeaker, _ start: TimeInterval, _ end: TimeInterval, _ text: String, label: String? = nil) -> MeetingSegment {
        MeetingSegment(speaker: speaker, start: start, end: end, text: text, speakerLabel: label)
    }

    private static func build(_ segments: [MeetingSegment]) -> [MeetingSegment] {
        MeetingTurnBuilder.turns(segments)
    }

    private static func words(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition { failures.append("  line \(line): \(message)") }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected { failures.append("  line \(line): expected \(expected), got \(actual)") }
    }
}
