import Foundation

/// How a meeting's title and attendees are chosen from the calendar event
/// matched by time and the call app's window title. All titles and names are
/// invented.
enum MeetingTitleResolverTests {
    static func run() {
        testJunkWindowTitlesAreUninformative()
        testCalendarSurvivesAnUninformativeWindowTitle()
        testSpecificWindowTitleOverridesOnlyAWeakMatch()
        testWeakMatchWindow()
    }

    private static let event = CalendarMatch(
        title: "Pilot planning", attendees: ["Priya Shah", "sam@acme.example"], seriesID: "series-1")

    private static func resolve(_ event: CalendarMatch?, _ window: String?) -> ResolvedMeetingIdentity {
        MeetingTitleResolver.resolve(event: event, windowTitle: window, fallback: "Zoom call at 3:30 PM")
    }

    private static func testJunkWindowTitlesAreUninformative() {
        for junk in [
            "", "   ", "Zoom Workplace", "Zoom Meeting", "Google Meet", "Microsoft Teams", "Meet - abc-defg-hij",
            "abc-defg-hij", "Google Chrome", "Safari", "New Tab", "Zoom 812 3456 7890",
            "\u{1F534} Live: Product launch stream", "\u{25B6} Lo-fi beats to focus to", "\u{1F50A} Weekly sync",
        ] {
            expect(MeetingTitleResolver.isUninformativeWindowTitle(junk), "uninformative: \(junk)")
        }
        for specific in ["Pilot planning", "Priya / Sam", "Design review: checkout", "Team sync", "New hire onboarding"] {
            expect(!MeetingTitleResolver.isUninformativeWindowTitle(specific), "specific: \(specific)")
        }
    }

    private static func testCalendarSurvivesAnUninformativeWindowTitle() {
        // A window title that shares no word with the event but carries no
        // information of its own must not throw the event away.
        for junk in ["Zoom Workplace", "Meet - abc-defg-hij", "Google Chrome", "\u{1F534} Live: Product launch stream"] {
            let identity = resolve(event, junk)
            expectEqual(identity.title, "Pilot planning")
            expectEqual(identity.titleSource, .calendar)
            expectEqual(identity.attendees, ["Priya Shah", "sam@acme.example"])
            expectEqual(identity.seriesID, "series-1")
            // Even when the match is weak, junk never wins.
            var weak = event
            weak.isWeakMatch = true
            expectEqual(resolve(weak, junk).attendees, weak.attendees)
        }
        // No calendar event: a junk window title is no better than the
        // time-based fallback.
        expectEqual(resolve(nil, "\u{1F534} Live: Product launch stream").title, "Zoom call at 3:30 PM")
        expectEqual(resolve(nil, "Zoom Workplace").title, "Zoom call at 3:30 PM")
        expectEqual(resolve(nil, "Acme renewal").title, "Acme renewal")
    }

    private static func testSpecificWindowTitleOverridesOnlyAWeakMatch() {
        // Specific, disagreeing title, event squarely in progress: the
        // calendar wins (another tab or window may simply be in front).
        let strong = resolve(event, "Acme renewal")
        expectEqual(strong.title, "Pilot planning")
        expectEqual(strong.attendees, event.attendees)

        // Same title, but the event barely overlaps the call: the screen wins
        // and the event's attendees are not borrowed.
        var weak = event
        weak.isWeakMatch = true
        let overridden = resolve(weak, "Acme renewal")
        expectEqual(overridden.title, "Acme renewal")
        expectEqual(overridden.titleSource, .generic)
        expectEqual(overridden.attendees, [])
        expectEqual(overridden.calendarEventTitle, nil)

        // A window title that agrees with the event keeps the event either way.
        expectEqual(resolve(weak, "Pilot planning - Google Meet").attendees, event.attendees)
    }

    private static func testWeakMatchWindow() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let end = start.addingTimeInterval(30 * 60)
        func weak(_ offset: TimeInterval) -> Bool {
            MeetingTitleResolver.isWeakMatch(eventStart: start, eventEnd: end, callStart: start.addingTimeInterval(offset))
        }
        expect(weak(-90), "Joining before the event starts is a weak match")
        expect(!weak(0), "Starting on time is a strong match")
        expect(!weak(10 * 60), "Mid-event is a strong match")
        expect(weak(27 * 60), "Three minutes before the end is a weak match")
        expect(weak(32 * 60), "After the end is a weak match")
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #fileID, line: UInt = #line) {
        if !condition {
            print("MeetingTitleResolverTests failure at \(file):\(line): \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #fileID, line: UInt = #line) {
        if actual != expected {
            print("MeetingTitleResolverTests failure at \(file):\(line): expected \(expected), got \(actual)")
            exit(1)
        }
    }
}
