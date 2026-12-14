import Foundation

/// Map → store → reduce meeting notes: windowing, grounding, retries,
/// relabelling, live notes, and the reduce step, with a scripted model.
enum MeetingNotesPipelineTests {
    static func run() {
        testWindowRecordsDecodeTolerantly()
        testCorrectionFixesWindowNotes()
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

