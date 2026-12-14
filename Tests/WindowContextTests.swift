import Foundation

enum WindowContextTests {
    static func run() {
        testBrowserTitleStripsBrowserSuffix()
        testBrowserTitleStripsProfileSuffixAfterBrowser()
        testBrowserTitleLeavesOrdinaryTitlesAlone()
        testMeetingWindowTitleDoesNotLeakBrowserName()
    }

    // MARK: BrowserTitle

    private static func testBrowserTitleStripsBrowserSuffix() {
        expectEqual(BrowserTitle.clean("Inbox - Mozilla Firefox"), "Inbox")
        expectEqual(BrowserTitle.clean("Inbox — Mozilla Firefox"), "Inbox")
        expectEqual(BrowserTitle.clean("Inbox — Mozilla Firefox Private Browsing"), "Inbox")
        expectEqual(BrowserTitle.clean("Release notes — Firefox Developer Edition"), "Release notes")
        expectEqual(BrowserTitle.clean("Quarterly plan - Google Chrome"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - Google Chrome Canary"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Docs — Arc"), "Docs")
        expectEqual(BrowserTitle.clean("Docs - Brave"), "Docs")
        expectEqual(BrowserTitle.clean("Docs — Safari"), "Docs")
        expectEqual(BrowserTitle.clean("Docs - Microsoft Edge"), "Docs")
        // Edge writes its name with a zero-width space between the words.
        expectEqual(BrowserTitle.clean("Docs - Microsoft\u{200B} Edge"), "Docs")
        expectEqual(BrowserTitle.clean("Docs - Chromium"), "Docs")
        expectEqual(BrowserTitle.clean("Docs | Vivaldi"), "Docs")
        // A page title that itself contains a dash keeps it.
        expectEqual(BrowserTitle.clean("Plan - draft 2 - Google Chrome"), "Plan - draft 2")
    }

    private static func testBrowserTitleStripsProfileSuffixAfterBrowser() {
        expectEqual(BrowserTitle.clean("Quarterly plan - Google Chrome - Work (example.com)"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - Google Chrome - Personal"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - Brave - Profile 2"), "Quarterly plan")
        // Edge puts the profile before its own name.
        expectEqual(BrowserTitle.clean("Quarterly plan - Personal - Microsoft\u{200B} Edge"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - Profile 3 - Microsoft Edge"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - [InPrivate] - Microsoft Edge"), "Quarterly plan")
        // ...but an ordinary trailing segment before Edge's name is page text.
        expectEqual(BrowserTitle.clean("Quarterly plan - Draft - Microsoft Edge"), "Quarterly plan - Draft")
    }

    private static func testBrowserTitleLeavesOrdinaryTitlesAlone() {
        expectEqual(BrowserTitle.clean("Quarterly plan"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("  Quarterly plan \n"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Claude Monet - Wikipedia"), "Claude Monet - Wikipedia")
        // The browser name must be the whole trailing segment.
        expectEqual(BrowserTitle.clean("Book review - Brave New World"), "Book review - Brave New World")
        expectEqual(BrowserTitle.clean("Why Google Chrome is slow"), "Why Google Chrome is slow")
        expectEqual(BrowserTitle.clean("Google Chrome"), "")
        expectEqual(BrowserTitle.clean(""), "")
    }

    // MARK: MeetingWindowTitle

    private static func testMeetingWindowTitleDoesNotLeakBrowserName() {
        expectEqual(
            MeetingWindowTitle.clean("Launch sync - Google Meet - Google Chrome - Work (example.com)", appName: "Google Meet"),
            "Launch sync"
        )
        expectEqual(
            MeetingWindowTitle.clean("Design review - Google Chrome - Personal", appName: "Google Meet"),
            "Design review"
        )
        expectEqual(
            MeetingWindowTitle.clean("Weekly sync | Microsoft Teams - Personal - Microsoft\u{200B} Edge", appName: "Microsoft Teams"),
            "Weekly sync"
        )
        expectEqual(
            MeetingWindowTitle.clean("Standup — Mozilla Firefox Private Browsing", appName: "Google Meet"),
            "Standup"
        )
        // Existing behaviour is unchanged.
        expectEqual(MeetingWindowTitle.clean("Launch sync - Google Meet", appName: "Google Meet"), "Launch sync")
        expectEqual(MeetingWindowTitle.clean("Launch - Google Meet - Google Chrome", appName: "Google Meet"), "Launch")
        expect(MeetingWindowTitle.clean("Zoom Meeting", appName: "Zoom") == nil, "Generic Zoom title must stay rejected")
        expect(
            MeetingWindowTitle.clean("abc-defg-hij - Google Chrome - Work (example.com)", appName: "Google Meet") == nil,
            "A bare room code behind a profile suffix must stay rejected"
        )
        expect(MeetingWindowTitle.clean("Google Chrome", appName: "Google Meet") == nil, "A bare browser name is not a title")
    }

    // MARK: Helpers

    private static func expectEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        expect(actual == expected, "Expected \(expected), got \(actual)", file: file, line: line)
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !condition {
            fatalError("\(file):\(line): \(message)")
        }
    }
}
