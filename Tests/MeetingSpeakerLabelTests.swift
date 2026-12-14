import Foundation

/// Speaker-label rules applied after diarization, built from synthetic
/// transcript lines and diarizer turns (no audio, no model). Every name and
/// line here is invented.
enum MeetingSpeakerLabelTests {
    static func run() {
        testSingleRemoteAttendeeIsOneSpeaker()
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
        let group = MeetingDiarizer.labelSpeakers(
            them, system: system, mic: .empty,
            context: MeetingSpeakerContext(remoteNames: ["Priya", "Sam", "Lee", "Dana"]))
        expect(Set(group.compactMap(\.speakerLabel)).count > 1, "A group call keeps its remote clusters")

        // Attendees that contradict a "1:1" title win: three people is not a 1:1.
        let contradicted = MeetingSpeakerContext(remoteNames: ["Priya", "Sam", "Lee"], knownOneOnOne: true)
        expect(!contradicted.hasSingleRemote, "Three named attendees override a 1:1 title")
    }

    // MARK: Helpers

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
