import Foundation

enum MeetingTabTests {
    static func run() {
        testOnScreenContextDefaultsOnAndRemembersOff()
        testScreenContextStatusNamesWhatIsMissing()
        testWhichMeetingsStillNeedNotes()
    }

    private static func testOnScreenContextDefaultsOnAndRemembersOff() {
        let suite = "megaphone.tests.onscreen.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        expect(OnScreenContext.isEnabled(in: defaults), "on until the user turns it off")
        OnScreenContext.setEnabled(false, in: defaults)
        expect(!OnScreenContext.isEnabled(in: defaults), "off is remembered")
        // The setting predates this type under the key Ask Megaphone used,
        // so a choice made there carries over.
        expectEqual(OnScreenContext.storageKey, "wake_screen_context_enabled")
    }

    private static func testScreenContextStatusNamesWhatIsMissing() {
        expectEqual(OnScreenContext.status(enabled: true, accessibilityTrusted: true), .ready)
        // The setting wins: with it off the permission is beside the point.
        expectEqual(OnScreenContext.status(enabled: false, accessibilityTrusted: true), .turnedOff)
        expectEqual(OnScreenContext.status(enabled: false, accessibilityTrusted: false), .turnedOff)
        expectEqual(OnScreenContext.status(enabled: true, accessibilityTrusted: false), .needsAccessibility)
    }

    private static func testWhichMeetingsStillNeedNotes() {
        func meeting(_ status: MeetingNotesStatus, spoken: Bool = true, issue: String? = nil) -> MeetingRecord {
            var record = MeetingRecord(title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
            record.status = status
            record.notesIssue = issue
            if spoken {
                record.segments = [MeetingSegment(speaker: .me, start: 0, end: 4, text: "Let us ship it on Friday.")]
            }
            return record
        }
        expect(meeting(.transcriptOnly).needsNotes, "a transcript with no notes can be written up")
        expect(meeting(.ready, issue: "Part of the call could not be summarised.").needsNotes,
               "incomplete notes can be tried again")
        expect(!meeting(.ready).needsNotes, "finished notes are left alone")
        expect(!meeting(.transcriptOnly, spoken: false).needsNotes, "nothing was said, so there is nothing to write")
        expect(!meeting(.live).needsNotes, "a call still in progress is not ready")
        expect(!meeting(.processing).needsNotes, "notes already being written")
    }

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition {
            print("MeetingTabTests failure at line \(line): \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected {
            print("MeetingTabTests failure at line \(line): expected \(expected), got \(actual)")
            exit(1)
        }
    }
}
