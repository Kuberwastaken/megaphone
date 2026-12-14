import Foundation

/// The readable meeting transcript is assembled from two separately
/// recognised tracks. These tests pin down how word timing is kept and how
/// segments become turns a person can read.
enum MeetingTurnBuilderTests {
    static func run() {
        testWordTimingsFromRecogniserRuns()
        testWordTimingsSurviveSaving()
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

    // MARK: - Helpers

    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition { failures.append("  line \(line): \(message)") }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected { failures.append("  line \(line): expected \(expected), got \(actual)") }
    }
}
