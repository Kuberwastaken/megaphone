import Foundation

/// Speaker-label rules applied after diarization, built from synthetic
/// transcript lines and diarizer turns (no audio, no model). Every name and
/// line here is invented.
enum MeetingSpeakerLabelTests {
    static func run() {
        testSingleRemoteAttendeeIsOneSpeaker()
        testSecondMicVoiceNeedsSubstanceToBeInRoom()
        testPhantomRemoteSpeakersAreAbsorbed()
        testNoLabelFlipsInsideATurn()
        testNamesApplyOnlyOnUnambiguousEvidence()
    }

    // MARK: Rule 1 — one known remote attendee means one remote speaker

    private static func testSingleRemoteAttendeeIsOneSpeaker() {
        // The diarizer carves one remote person into three clusters, and one
        // short reply falls outside every turn.
        let system = diar([(0, 10, "S0"), (10, 20, "S1"), (20, 30, "S2"), (30, 40, "S0")])
        let them = [
            line(.them, 0.5, 9.5, "Thanks for making time today, I wanted to walk through the plan."),
            line(.them, 10.5, 19.5, "The first milestone is the pilot with the Acme team in March."),
            line(.them, 20.5, 29.5, "After that we scale to the remaining regions over the summer."),
            line(.them, 30.5, 39.5, "Does that timeline work on your side or is it too tight?"),
            line(.them, 80, 81, "Sure."),
        ]
        let me = [line(.me, 41, 45, "That works, let us lock it in.")]

        let named = MeetingDiarizer.labelSpeakers(
            them + me, system: system, mic: .empty,
            context: MeetingSpeakerContext(remoteNames: ["Priya"]))
        expectEqual(named.filter { $0.speaker == .them }.map(\.speakerLabel), Array(repeating: "Priya", count: 5))
        expectEqual(named.first { $0.speaker == .me }?.speakerLabel, nil)

        // A call known to be 1:1 without the person's name: one unlabelled
        // remote voice (rendered as "Them"), never "Speaker N".
        let anonymous = MeetingDiarizer.labelSpeakers(
            them, system: system, mic: .empty,
            context: MeetingSpeakerContext(knownOneOnOne: true))
        expect(anonymous.allSatisfy { $0.speakerLabel == nil }, "A known 1:1 never shows Speaker N")

        // Several known attendees: the far side is still split by voice.
        let groupTurns = (0..<3).flatMap { i in
            ["S0", "S1", "S2"].enumerated().flatMap { j, s in run(1, from: Double(i * 33 + j * 11), speaker: s) }
        }
        let (groupLines, groupSystem) = track(.them, groupTurns)
        let group = MeetingDiarizer.labelSpeakers(
            groupLines, system: groupSystem, mic: .empty,
            context: MeetingSpeakerContext(remoteNames: ["Priya", "Sam", "Lee", "Dana"]))
        expect(Set(group.compactMap(\.speakerLabel)).count > 1, "A group call keeps its remote clusters")

        // Attendees that contradict a "1:1" title win: three people is not a 1:1.
        let contradicted = MeetingSpeakerContext(remoteNames: ["Priya", "Sam", "Lee"], knownOneOnOne: true)
        expect(!contradicted.hasSingleRemote, "Three named attendees override a 1:1 title")
    }

    // MARK: Rule 2 — do not invent a second person in the room

    private static func testSecondMicVoiceNeedsSubstanceToBeInRoom() {
        func micLabels(_ turns: [Turn]) -> [String?] {
            let (lines, result) = track(.me, turns)
            return MeetingDiarizer.labelSpeakers(lines, system: .empty, mic: result, context: MeetingSpeakerContext())
                .map(\.speakerLabel)
        }
        // The user's own backchannels and bleed split off as a second cluster:
        // 42 s and 17% of mic speech, but every line a 4-word fragment.
        var fragments: [Turn] = []
        var t: TimeInterval = 0
        for i in 0..<20 {
            fragments.append((t, t + 10, "S0", words(15)))
            t += 10.4
            if i < 14 { fragments.append((t, t + 3, "S1", words(4))); t += 3.4 }
        }
        expect(micLabels(fragments).allSatisfy { $0 == nil }, "A fragment-only second mic cluster stays You")

        // Full sentences, but only 20 s of them: too little to be a person.
        let brief = run(8, from: 0, speaker: "S0") + run(2, from: 100, speaker: "S1")
        expect(micLabels(brief).allSatisfy { $0 == nil }, "20 s of a second voice stays You")

        // 40 s of sentences in a ten-minute monologue: only 6% of mic speech.
        let minor = run(60, from: 0, speaker: "S0") + run(4, from: 700, speaker: "S1")
        expect(micLabels(minor).allSatisfy { $0 == nil }, "A 6% second voice stays You")

        // A colleague really in the room: a minute of full sentences, 23% of
        // mic speech. Shown, numbered from 1.
        let colleague = run(20, from: 0, speaker: "S0") + run(6, from: 300, speaker: "S1")
        let labels = micLabels(colleague)
        expectEqual(labels.filter { $0 == "You" }.count, 20)
        expectEqual(labels.filter { $0 == "In-room 1" }.count, 6)
    }

    // MARK: Rule 3 — absorb phantom speakers

    private static func testPhantomRemoteSpeakersAreAbsorbed() {
        // Two real remote voices alternate; S1 speaks first. Two phantom
        // clusters hold one or two short lines; S3 has only five lines but
        // 30 s of real speech, so it is a person, not a phantom.
        var turns: [Turn] = []
        for i in 0..<3 {
            let base = Double(i) * 60
            turns += run(1, from: base, speaker: "S1") + run(1, from: base + 11, speaker: "S0")
            turns += run(1, from: base + 22, speaker: "S1") + run(1, from: base + 33, speaker: "S0")
        }
        turns.append((44, 45, "S5", "Direct."))             // 1 s after S0's line -> S0
        turns.append((46.5, 47.5, "S5", "Right."))          // still nearest S0
        turns.append((117, 119, "S7", "Right, yes."))       // 1 s before S1's line at 120 -> S1
        turns += run(5, from: 200, speaker: "S3", length: 6, pause: 1)
        turns.sort { $0.start < $1.start }
        let (lines, system) = track(.them, turns)

        let labelled = MeetingDiarizer.labelSpeakers(lines, system: system, mic: .empty, context: MeetingSpeakerContext())
        func label(at start: TimeInterval) -> String? { labelled.first { $0.start == start }?.speakerLabel }
        expectEqual(label(at: 44), "Speaker 2")      // folded into S0, the second voice to speak
        expectEqual(label(at: 46.5), "Speaker 2")
        expectEqual(label(at: 117), "Speaker 1")     // folded into S1
        expectEqual(label(at: 0), "Speaker 1")       // first to speak is Speaker 1 whatever its raw id
        expectEqual(label(at: 200), "Speaker 3")     // contiguous numbering, no gaps
        expectEqual(Set(labelled.compactMap(\.speakerLabel)), ["Speaker 1", "Speaker 2", "Speaker 3"])

        // The phantom rule on its own: when every cluster is tiny, the busiest
        // one anchors the rest instead of everything vanishing.
        let tiny = [
            MeetingSegment(speaker: .them, start: 0, end: 4, text: "Okay.", speakerLabel: "R_S0"),
            MeetingSegment(speaker: .them, start: 5, end: 6, text: "Yes.", speakerLabel: "R_S1"),
        ]
        expectEqual(MeetingDiarizer.absorbPhantomSpeakers(tiny).map(\.speakerLabel), ["R_S0", "R_S0"])
    }

    // MARK: Rule 4 — no label flips inside a turn

    private static func testNoLabelFlipsInsideATurn() {
        // Far side: S0 and S1 are both substantial; S2 is a minor voice (six
        // short lines, too many to be a phantom) that only ever cuts into S0.
        var turns: [Turn] = run(4, from: 0, speaker: "S0") + run(4, from: 100, speaker: "S1")
        // A genuine quick exchange between two substantial speakers stays.
        turns += [(200, 202, "S0", "Did you ship the build?"), (202.3, 202.8, "S1", "Yes."), (203.1, 205, "S0", "Great, thanks for that.")]
        // A tiny fragment that continues S0's unfinished sentence is S0's.
        turns += [(300, 303, "S0", "and then we can move the"), (303.2, 304.5, "S1", "launch date back"), (307, 317, "S1", words(15))]
        // A, B, A with a short B from a minor voice, under a second apart.
        for k in 0..<6 {
            let base = 400 + Double(k) * 20
            turns += [(base, base + 8, "S0", words(15)), (base + 8.4, base + 10.4, "S2", "Sure thing."), (base + 10.8, base + 18, "S0", words(15))]
        }
        // The same shape with 1.5 s pauses is a real turn change and stays.
        turns += [(600, 608, "S0", words(15)), (609.5, 611, "S1", "Okay."), (612.5, 620, "S0", words(15))]
        let (lines, system) = track(.them, turns)
        let remote = MeetingDiarizer.labelSpeakers(lines, system: system, mic: .empty, context: MeetingSpeakerContext())
        func label(_ segments: [MeetingSegment], at start: TimeInterval) -> String? { segments.first { $0.start == start }?.speakerLabel }
        expectEqual(label(remote, at: 202.3), "Speaker 2")
        expectEqual(label(remote, at: 303.2), "Speaker 1")
        expectEqual(label(remote, at: 307), "Speaker 2")
        expectEqual(label(remote, at: 408.4), "Speaker 1")
        expectEqual(label(remote, at: 609.5), "Speaker 2")
        expectEqual(Set(remote.compactMap(\.speakerLabel)), ["Speaker 1", "Speaker 2"])

        // Mic side with a real colleague in the room: a fragment inside the
        // user's unfinished sentence is the user's; a quick exchange stays.
        var mic: [Turn] = run(20, from: 0, speaker: "S0") + run(6, from: 300, speaker: "S1")
        mic += [(500, 503, "S0", "so what I was saying is"), (503.3, 503.8, "S1", "that"), (504.1, 507, "S0", "we wait a week.")]
        mic += [(600, 602, "S0", "Should we wait?"), (602.3, 602.8, "S1", "No."), (603.1, 604, "S0", "Okay then.")]
        let (micLines, micResult) = track(.me, mic)
        let local = MeetingDiarizer.labelSpeakers(micLines, system: .empty, mic: micResult, context: MeetingSpeakerContext())
        expectEqual(label(local, at: 503.3), "You")
        expectEqual(label(local, at: 602.3), "In-room 1")
    }

    // MARK: Rule 5 — name what can be named, never guess

    private static func testNamesApplyOnlyOnUnambiguousEvidence() {
        func remoteLabels(_ turns: [Turn], names: [String]) -> [String?] {
            let (lines, system) = track(.them, turns.sorted { $0.start < $1.start })
            return MeetingDiarizer.labelSpeakers(lines, system: system, mic: .empty,
                                                 context: MeetingSpeakerContext(remoteNames: names))
                .map(\.speakerLabel)
        }
        // Four raw clusters, two of them phantoms, two attendees: once the
        // phantoms are merged the counts match and the names apply.
        let busy = run(6, from: 0, speaker: "S0")                  // 60 s, the busiest voice
        let quiet = run(3, from: 100, speaker: "S1")               // 30 s
        let phantoms: [Turn] = [(66, 67, "S4", "Direct."), (134, 135, "S6", "Right.")]
        let named = remoteLabels(busy + quiet + phantoms, names: ["Priya", "Sam"])
        expectEqual(named.filter { $0 == "Priya" }.count, 7)      // S0's six lines plus the phantom beside them
        expectEqual(named.filter { $0 == "Sam" }.count, 4)
        expect(!named.contains { $0?.hasPrefix("Speaker") == true }, "Matched counts leave no Speaker N")

        // Three real voices, two attendees: no way to tell who is who, so no
        // names at all rather than a guess.
        let third = run(3, from: 200, speaker: "S2")
        let unmatched = remoteLabels(busy + quiet + third, names: ["Priya", "Sam"])
        expectEqual(Set(unmatched.compactMap { $0 }), ["Speaker 1", "Speaker 2", "Speaker 3"])

        // Merging leaves a single remote voice on a call with several
        // attendees: it could be any of them, and "Speaker 1" alone says
        // nothing, so the lines keep the plain remote label.
        let single = run(6, from: 0, speaker: "S0") + [(66, 67, "S1", "Direct."), (68, 69, "S1", "Right.")]
        let lone = remoteLabels(single + run(2, from: 300, speaker: "S2", length: 3), names: ["Priya", "Sam", "Lee"])
        expect(lone.allSatisfy { $0 == nil }, "One surviving remote voice on a group call is not named or numbered")
    }

    // MARK: Helpers

    typealias Turn = (start: TimeInterval, end: TimeInterval, speaker: String, text: String)

    /// Transcript lines on one track plus a diarization whose turns coincide
    /// with them, so each line's true speaker is the turn it came from.
    private static func track(_ speaker: MeetingSpeaker, _ turns: [Turn]) -> ([MeetingSegment], DiarResult) {
        (turns.map { line(speaker, $0.start, $0.end, $0.text) },
         diar(turns.map { ($0.start, $0.end, $0.speaker) }))
    }

    /// `count` back-to-back turns by one speaker, each `length` seconds long
    /// with a short pause after it and `wordCount` words of text.
    private static func run(_ count: Int, from start: TimeInterval, speaker: String,
                            length: TimeInterval = 10, pause: TimeInterval = 1, wordCount: Int = 15) -> [Turn] {
        (0..<count).map { i -> Turn in
            let s = start + Double(i) * (length + pause)
            return (s, s + length, speaker, words(wordCount))
        }
    }

    /// An invented, finished sentence of exactly `count` words.
    private static func words(_ count: Int) -> String {
        let pool = ["we", "could", "move", "the", "pilot", "to", "next", "month", "and", "keep",
                    "scope", "small", "so", "review", "goes", "faster", "for", "everyone", "on", "it"]
        return (0..<count).map { pool[$0 % pool.count] }.joined(separator: " ") + "."
    }

    private static func line(_ speaker: MeetingSpeaker, _ start: TimeInterval, _ end: TimeInterval, _ text: String) -> MeetingSegment {
        MeetingSegment(speaker: speaker, start: start, end: end, text: text)
    }

    /// A diarizer result from (start, end, speaker) turns, with talk times
    /// summed the way the engine does.
    private static func diar(_ turns: [(TimeInterval, TimeInterval, String)]) -> DiarResult {
        var times: [String: TimeInterval] = [:]
        for turn in turns { times[turn.2, default: 0] += turn.1 - turn.0 }
        return DiarResult(
            segments: turns.map { DiarSegment(start: $0.0, end: $0.1, speaker: $0.2) },
            speakingTimes: times, embeddings: nil)
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #fileID, line: UInt = #line) {
        if !condition {
            print("MeetingSpeakerLabelTests failure at \(file):\(line): \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #fileID, line: UInt = #line) {
        if actual != expected {
            print("MeetingSpeakerLabelTests failure at \(file):\(line): expected \(expected), got \(actual)")
            exit(1)
        }
    }
}
