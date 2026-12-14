import Foundation

enum WindowContextTests {
    static func run() {
        testBrowserTitleStripsBrowserSuffix()
        testBrowserTitleStripsProfileSuffixAfterBrowser()
        testBrowserTitleLeavesOrdinaryTitlesAlone()
        testMeetingWindowTitleDoesNotLeakBrowserName()
        testForegroundJobsAreGroupRootsUnderTheTerminal()
        testForegroundJobsIgnoreOtherTerminalsAndBackgroundGroups()
        testProcessArgumentsParsing()
        testKnownAppClassification()
        testBrowserURLFromAccessibilityValue()
        testBrowserURLFromAddressBarText()
        testBrowserURLHost()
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

    // MARK: Terminal processes

    private static func process(
        _ pid: Int32, parent: Int32, group: Int32, foreground: Int32 = 0, tty: Int32 = -1
    ) -> ProcessEntry {
        ProcessEntry(pid: pid, parentPID: parent, processGroup: group, terminalProcessGroup: foreground, terminalDevice: tty)
    }

    private static func testForegroundJobsAreGroupRootsUnderTheTerminal() {
        // terminal(100) -> server(110) -> login(200) -> shell(201) -> agent(202)
        // The agent's helpers share its process group; only the agent is the job.
        // A second tab: login(300) -> shell(301), idle at its prompt.
        let table: [ProcessEntry] = [
            process(1, parent: 0, group: 1),
            process(100, parent: 1, group: 100),
            process(110, parent: 100, group: 100),
            process(200, parent: 110, group: 200, foreground: 202, tty: 7),
            process(201, parent: 200, group: 201, foreground: 202, tty: 7),
            process(202, parent: 201, group: 202, foreground: 202, tty: 7),
            process(203, parent: 202, group: 202, foreground: 202, tty: 7),
            process(204, parent: 203, group: 202, foreground: 202, tty: 7),
            process(300, parent: 110, group: 300, foreground: 301, tty: 8),
            process(301, parent: 300, group: 301, foreground: 301, tty: 8),
        ]
        expectEqual(TerminalProcessTable.foregroundJobPIDs(in: table, underTerminal: 100), [202, 301])
    }

    private static func testForegroundJobsIgnoreOtherTerminalsAndBackgroundGroups() {
        let table: [ProcessEntry] = [
            process(100, parent: 1, group: 100),
            // A shell with a background job (group 402) and a foreground pipeline (group 403).
            process(400, parent: 100, group: 400, foreground: 403, tty: 9),
            process(401, parent: 400, group: 401, foreground: 403, tty: 9),
            process(402, parent: 401, group: 402, foreground: 403, tty: 9),
            process(403, parent: 401, group: 403, foreground: 403, tty: 9),
            process(404, parent: 401, group: 403, foreground: 403, tty: 9),
            // Another terminal app's tab, and a detached pty host with its own tty.
            process(500, parent: 1, group: 500),
            process(501, parent: 500, group: 501, foreground: 501, tty: 10),
            process(600, parent: 1, group: 600, foreground: 600, tty: 11),
            // No controlling terminal at all.
            process(700, parent: 100, group: 700),
        ]
        // Both halves of the pipeline are foreground jobs; the background job is not.
        expectEqual(TerminalProcessTable.foregroundJobPIDs(in: table, underTerminal: 100), [403, 404])
        expectEqual(TerminalProcessTable.foregroundJobPIDs(in: table, underTerminal: 999), [])
    }

    private static func testProcessArgumentsParsing() {
        func buffer(argc: Int32, _ parts: [String], padding: Int = 3) -> [UInt8] {
            var bytes = withUnsafeBytes(of: argc.littleEndian) { Array($0) }
            for (index, part) in parts.enumerated() {
                bytes += Array(part.utf8) + [0]
                if index == 0 { bytes += Array(repeating: 0, count: padding) }
            }
            return bytes
        }
        let parsed = ProcessArguments.parse(buffer(
            argc: 2,
            ["/opt/tools/versions/1.2.3", "agent", "--resume", "HOME=/Users/someone", "PATH=/usr/bin"]
        ))
        expectEqual(parsed?.executablePath, "/opt/tools/versions/1.2.3")
        expectEqual(parsed?.arguments ?? [], ["agent", "--resume"])

        let noPadding = ProcessArguments.parse(buffer(argc: 1, ["/bin/zsh", "-zsh", "TERM=xterm"], padding: 0))
        expectEqual(noPadding?.arguments ?? [], ["-zsh"])

        expect(ProcessArguments.parse([]) == nil, "Empty buffer must not parse")
        expect(ProcessArguments.parse([1, 0]) == nil, "Truncated argc must not parse")
        // argc claims more arguments than the buffer holds: keep what is there.
        let truncated = ProcessArguments.parse(buffer(argc: 5, ["/bin/sleep", "sleep", "10"]))
        expectEqual(truncated?.arguments ?? [], ["sleep", "10"])

        expectEqual(TerminalJob(pid: 1, executablePath: "/x/versions/2.0.1", arguments: ["claude"], workingDirectory: nil).name, "claude")
        expectEqual(TerminalJob(pid: 1, executablePath: "/bin/zsh", arguments: ["-zsh"], workingDirectory: nil).name, "zsh")
        expectEqual(TerminalJob(pid: 1, executablePath: "/usr/bin/vim", arguments: [], workingDirectory: nil).name, "vim")
        expectEqual(TerminalJob(pid: 1, executablePath: nil, arguments: ["/usr/local/bin/htop"], workingDirectory: nil).name, "htop")
    }

    private static func testKnownAppClassification() {
        for bundleID in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
                         "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm"] {
            expect(KnownApps.isTerminal(bundleID), "\(bundleID) should be a terminal")
        }
        expect(!KnownApps.isTerminal("com.microsoft.VSCode"), "Editors' integrated terminals are out of scope")
        expect(!KnownApps.isTerminal(nil), "Unknown app is not a terminal")
        for bundleID in ["com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "com.microsoft.edgemac",
                         "com.brave.Browser", "company.thebrowser.Browser"] {
            expect(KnownApps.isBrowser(bundleID), "\(bundleID) should be a browser")
        }
        expect(!KnownApps.isBrowser("com.anthropic.claudefordesktop"), "Desktop chat apps are not browsers")
        expect(!KnownApps.isBrowser("com.apple.Terminal"), "Terminal is not a browser")
    }

    // MARK: BrowserURL

    private static func testBrowserURLFromAccessibilityValue() {
        let url = URL(string: "https://example.com/docs?q=1")! as CFURL
        expectEqual(BrowserURL.string(fromAccessibilityValue: url), "https://example.com/docs?q=1")
        expectEqual(BrowserURL.string(fromAccessibilityValue: "https://example.com/a" as CFString), "https://example.com/a")
        expectEqual(BrowserURL.string(fromAccessibilityValue: "  https://example.com/a \n" as CFString), "https://example.com/a")
        expect(BrowserURL.string(fromAccessibilityValue: "" as CFString) == nil, "Empty string is no URL")
        expect(BrowserURL.string(fromAccessibilityValue: 42 as CFNumber) == nil, "A number is no URL")
        expect(BrowserURL.string(fromAccessibilityValue: nil) == nil, "Missing value is no URL")
    }

    private static func testBrowserURLFromAddressBarText() {
        expectEqual(BrowserURL.addressBarURL(fromFieldValue: "example.com/path/to?x=1"), "example.com/path/to?x=1")
        expectEqual(BrowserURL.addressBarURL(fromFieldValue: "https://example.com/"), "https://example.com/")
        expectEqual(BrowserURL.addressBarURL(fromFieldValue: " docs.example.org "), "docs.example.org")
        expectEqual(BrowserURL.addressBarURL(fromFieldValue: "localhost:3000/app"), "localhost:3000/app")
        expect(BrowserURL.addressBarURL(fromFieldValue: "how to cook rice") == nil, "Search text is not a URL")
        expect(BrowserURL.addressBarURL(fromFieldValue: "Search or enter address") == nil, "Placeholder is not a URL")
        expect(BrowserURL.addressBarURL(fromFieldValue: "rice") == nil, "A bare word is not a URL")
        expect(BrowserURL.addressBarURL(fromFieldValue: "") == nil, "Empty is not a URL")
        expect(BrowserURL.addressBarURL(fromFieldValue: "1.5") == nil, "A number is not a host")
    }

    private static func testBrowserURLHost() {
        expectEqual(BrowserURL.host(of: "https://claude.ai/new"), "claude.ai")
        expectEqual(BrowserURL.host(of: "claude.ai/chat/abc"), "claude.ai")
        expectEqual(BrowserURL.host(of: "HTTPS://ChatGPT.com/"), "chatgpt.com")
        expectEqual(BrowserURL.host(of: "https://claude.ai.example.com/x"), "claude.ai.example.com")
        expectEqual(BrowserURL.host(of: "localhost:3000/app"), "localhost")
        expect(BrowserURL.host(of: "file:///Users/someone/notes.txt") == nil, "File URLs have no host")
        expect(BrowserURL.host(of: "") == nil, "Empty has no host")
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
