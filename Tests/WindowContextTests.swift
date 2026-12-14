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
        testPromptSurfaceAgentIdentification()
        testPromptSurfaceCLITruePositives()
        testPromptSurfaceCLINearMisses()
        testPromptSurfaceWeb()
        testPromptSurfaceApps()
        testCaretTextBeforeCaret()
        testCaretTextSelectionRange()
        testWindowTitleFlattening()
        testCaptureBudget()
        testAppContextFromSnapshot()
        testDocumentURLForContextPacks()
    }

    // MARK: BrowserTitle

    private static let chrome = "com.google.Chrome"
    private static let firefox = "org.mozilla.firefox"
    private static let edge = "com.microsoft.edgemac"

    private static func testBrowserTitleStripsBrowserSuffix() {
        expectEqual(BrowserTitle.clean("Inbox - Mozilla Firefox", ownerBundleID: firefox), "Inbox")
        expectEqual(BrowserTitle.clean("Inbox — Mozilla Firefox", ownerBundleID: firefox), "Inbox")
        expectEqual(BrowserTitle.clean("Inbox — Mozilla Firefox Private Browsing", ownerBundleID: firefox), "Inbox")
        expectEqual(BrowserTitle.clean("Release notes — Firefox Developer Edition", ownerBundleID: "org.mozilla.firefoxdeveloperedition"), "Release notes")
        expectEqual(BrowserTitle.clean("Quarterly plan - Google Chrome", ownerBundleID: chrome), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - Google Chrome Canary", ownerBundleID: "com.google.Chrome.canary"), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Docs — Arc", ownerBundleID: "company.thebrowser.Browser"), "Docs")
        expectEqual(BrowserTitle.clean("Docs - Brave", ownerBundleID: "com.brave.Browser"), "Docs")
        expectEqual(BrowserTitle.clean("Docs — Safari", ownerBundleID: "com.apple.Safari"), "Docs")
        expectEqual(BrowserTitle.clean("Docs - Microsoft Edge", ownerBundleID: edge), "Docs")
        // Edge writes its name with a zero-width space between the words.
        expectEqual(BrowserTitle.clean("Docs - Microsoft\u{200B} Edge", ownerBundleID: edge), "Docs")
        expectEqual(BrowserTitle.clean("Docs - Chromium", ownerBundleID: "org.chromium.Chromium"), "Docs")
        expectEqual(BrowserTitle.clean("Docs | Vivaldi", ownerBundleID: "com.vivaldi.Vivaldi"), "Docs")
        // A page title that itself contains a dash keeps it.
        expectEqual(BrowserTitle.clean("Plan - draft 2 - Google Chrome", ownerBundleID: chrome), "Plan - draft 2")
    }

    private static func testBrowserTitleStripsProfileSuffixAfterBrowser() {
        expectEqual(BrowserTitle.clean("Quarterly plan - Google Chrome - Work (example.com)", ownerBundleID: chrome), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - Google Chrome - Personal", ownerBundleID: chrome), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - Brave - Profile 2", ownerBundleID: "com.brave.Browser"), "Quarterly plan")
        // Edge puts the profile before its own name.
        expectEqual(BrowserTitle.clean("Quarterly plan - Personal - Microsoft\u{200B} Edge", ownerBundleID: edge), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - Profile 3 - Microsoft Edge", ownerBundleID: edge), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Quarterly plan - [InPrivate] - Microsoft Edge", ownerBundleID: edge), "Quarterly plan")
        // ...but an ordinary trailing segment before Edge's name is page text.
        expectEqual(BrowserTitle.clean("Quarterly plan - Draft - Microsoft Edge", ownerBundleID: edge), "Quarterly plan - Draft")
    }

    private static func testBrowserTitleLeavesOrdinaryTitlesAlone() {
        expectEqual(BrowserTitle.clean("Quarterly plan", ownerBundleID: chrome), "Quarterly plan")
        expectEqual(BrowserTitle.clean("  Quarterly plan \n", ownerBundleID: chrome), "Quarterly plan")
        expectEqual(BrowserTitle.clean("Claude Monet - Wikipedia", ownerBundleID: chrome), "Claude Monet - Wikipedia")
        // The browser name must be the whole trailing segment.
        expectEqual(BrowserTitle.clean("Book review - Brave New World", ownerBundleID: "com.brave.Browser"), "Book review - Brave New World")
        expectEqual(BrowserTitle.clean("Why Google Chrome is slow", ownerBundleID: chrome), "Why Google Chrome is slow")
        expectEqual(BrowserTitle.clean("", ownerBundleID: chrome), "")
        // A browser name inside the title is page text, not a suffix.
        expectEqual(BrowserTitle.clean("Kickoff - Orion - Phase 2", ownerBundleID: "com.kagi.kagimacOS"), "Kickoff - Orion - Phase 2")
        expectEqual(BrowserTitle.clean("Kickoff - Orion - Phase 2", ownerBundleID: chrome), "Kickoff - Orion - Phase 2")
        expectEqual(BrowserTitle.clean("Tosca - Opera - Wikipedia", ownerBundleID: "com.operasoftware.Opera"), "Tosca - Opera - Wikipedia")
        expectEqual(BrowserTitle.clean("Tosca - Opera - Wikipedia", ownerBundleID: chrome), "Tosca - Opera - Wikipedia")
        // Only the owning browser's name is removed.
        expectEqual(BrowserTitle.clean("Field notes - Safari", ownerBundleID: chrome), "Field notes - Safari")
        expectEqual(BrowserTitle.clean("Field notes - Safari", ownerBundleID: "com.apple.Safari"), "Field notes")
        // A title that is just a word that happens to be a browser name stays.
        expectEqual(BrowserTitle.clean("Zen", ownerBundleID: "app.zen-browser.zen"), "Zen")
        expectEqual(BrowserTitle.clean("Zen", ownerBundleID: chrome), "Zen")
        expectEqual(BrowserTitle.clean("Google Chrome", ownerBundleID: chrome), "Google Chrome")
        // Not a browser, or unknown owner: untouched apart from trimming.
        expectEqual(BrowserTitle.clean("Notes - Google Chrome ", ownerBundleID: "com.apple.Notes"), "Notes - Google Chrome")
        expectEqual(BrowserTitle.clean("Notes - Google Chrome", ownerBundleID: nil), "Notes - Google Chrome")
    }

    // MARK: MeetingWindowTitle

    private static func testMeetingWindowTitleDoesNotLeakBrowserName() {
        expectEqual(
            MeetingWindowTitle.clean("Launch sync - Google Meet - Google Chrome - Work (example.com)", appName: "Google Chrome", browserBundleID: chrome),
            "Launch sync"
        )
        expectEqual(
            MeetingWindowTitle.clean("Design review - Google Chrome - Personal", appName: "Google Chrome", browserBundleID: chrome),
            "Design review"
        )
        expectEqual(
            MeetingWindowTitle.clean("Weekly sync | Microsoft Teams - Personal - Microsoft\u{200B} Edge", appName: "Microsoft Edge", browserBundleID: edge),
            "Weekly sync"
        )
        expectEqual(
            MeetingWindowTitle.clean("Standup — Mozilla Firefox Private Browsing", appName: "Firefox", browserBundleID: firefox),
            "Standup"
        )
        // A browser name inside a meeting title survives.
        expectEqual(
            MeetingWindowTitle.clean("Kickoff - Orion - Phase 2 - Google Meet - Google Chrome", appName: "Google Chrome", browserBundleID: chrome),
            "Kickoff - Orion - Phase 2"
        )
        // A meeting titled like a browser in a native call app keeps its name.
        expectEqual(MeetingWindowTitle.clean("Zen", appName: "Zoom"), "Zen")
        // Existing behaviour is unchanged.
        expectEqual(MeetingWindowTitle.clean("Launch sync - Google Meet", appName: "Google Chrome", browserBundleID: chrome), "Launch sync")
        expectEqual(MeetingWindowTitle.clean("Launch - Google Meet - Google Chrome", appName: "Google Chrome", browserBundleID: chrome), "Launch")
        expect(MeetingWindowTitle.clean("Zoom Meeting", appName: "Zoom") == nil, "Generic Zoom title must stay rejected")
        expect(
            MeetingWindowTitle.clean("abc-defg-hij - Google Chrome - Work (example.com)", appName: "Google Chrome", browserBundleID: chrome) == nil,
            "A bare room code behind a profile suffix must stay rejected"
        )
        expect(MeetingWindowTitle.clean("Google Chrome", appName: "Google Chrome", browserBundleID: chrome) == nil, "A bare browser name is not a title")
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
        expectEqual(truncated?.argumentCount ?? -1, 5)
        // More arguments than the cap: the count tells the caller argv was cut.
        let many = ProcessArguments.parse(buffer(argc: 4, ["/bin/x", "x", "a", "b", "c"]), maxArguments: 2)
        expectEqual(many?.arguments ?? [], ["x", "a"])
        expectEqual(many?.argumentCount ?? -1, 4)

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

    // MARK: PromptSurface

    private static let home = "/Users/someone"
    private static let claudeBinary = "/Users/someone/.local/share/claude/versions/2.1.300"
    private static let codexBinary = "/opt/homebrew/bin/codex"

    /// A terminal job. `path: "auto"` puts `claude`/`codex` in a standard
    /// install location; pass nil for an unknown executable.
    private static func job(
        _ arguments: [String],
        path: String? = "auto",
        cwd: String? = nil,
        pid: Int32 = 10,
        argumentCount: Int? = nil
    ) -> TerminalJob {
        var executable = path
        if path == "auto" {
            switch arguments.first.map({ ($0 as NSString).lastPathComponent }) {
            case "claude": executable = claudeBinary
            case "codex": executable = codexBinary
            default: executable = nil
            }
        }
        return TerminalJob(pid: pid, executablePath: executable, arguments: arguments, workingDirectory: cwd, argumentCount: argumentCount)
    }

    private static func agentOf(_ job: TerminalJob) -> PromptSurface.Vendor? {
        PromptSurface.agent(of: job, homeDirectory: home)
    }

    private static func classify(_ snapshot: WindowContextSnapshot) -> PromptSurface {
        PromptSurface.classify(snapshot, homeDirectory: home)
    }

    private static let claudeJob = job(["claude"], path: "/Users/someone/.local/share/claude/versions/2.1.300", cwd: "/Users/someone/src/sample-app", pid: 11)
    private static let codexJob = job(["codex"], path: "/opt/homebrew/bin/codex", cwd: "/Users/someone/src/sample-app", pid: 12)
    private static let shellJob = job(["-zsh"], path: "/bin/zsh", cwd: "/Users/someone/src/sample-app", pid: 13)

    private static func terminal(
        _ title: String?,
        _ jobs: [TerminalJob],
        bundleID: String = "com.apple.Terminal"
    ) -> WindowContextSnapshot {
        WindowContextSnapshot(
            appName: "Terminal",
            bundleIdentifier: bundleID,
            processIdentifier: 100,
            windowTitle: title,
            terminal: TerminalHint(windowTitle: title, foregroundJobs: jobs)
        )
    }

    private static func browser(_ url: String?, title: String? = nil, bundleID: String = "com.google.Chrome") -> WindowContextSnapshot {
        WindowContextSnapshot(
            appName: "Browser",
            bundleIdentifier: bundleID,
            processIdentifier: 200,
            windowTitle: title,
            documentURL: url,
            pageTitle: title.map { BrowserTitle.clean($0, ownerBundleID: bundleID) }
        )
    }

    private static func testPromptSurfaceAgentIdentification() {
        // Interactive sessions, identified by argv[0] or the executable name.
        expect(agentOf(claudeJob) == .claude, "Native CLI via argv0")
        expect(agentOf(job(["/Users/someone/.local/bin/claude"])) == .claude, "Full-path argv0")
        expect(agentOf(job(["x"], path: "/opt/homebrew/Caskroom/claude-code/2.1.300/claude")) == .claude, "Executable name in a Homebrew prefix")
        expect(agentOf(job(["claude", "--resume", "abc"])) == .claude, "Resuming with a session id")
        expect(agentOf(job(["claude", "-c"])) == .claude, "Continuing")
        expect(agentOf(job(["claude", "--model", "opus"])) == .claude, "A flag's value is not a subcommand")
        expect(agentOf(job(["claude", "--model=opus", "--dangerously-skip-permissions"])) == .claude, "Flags only")
        expect(agentOf(job(["claude", "--dangerously-skip-permissions", "--model", "some-model", "--effort", "high"])) == .claude, "Effort takes a value")
        expect(agentOf(job(["claude", "fix the login bug"])) == .claude, "Initial prompt")
        expect(agentOf(codexJob) == .openAI, "Native Codex")
        expect(agentOf(job(["codex", "resume"])) == .openAI, "Resuming Codex")
        expect(agentOf(job(["codex", "-m", "some-model", "add tests please"])) == .openAI, "Codex with a model and a prompt")

        // Not an interactive prompt.
        expect(agentOf(job(["claude", "-p", "summarise this"])) == nil, "Print mode takes no typed prompt")
        expect(agentOf(job(["claude", "--print", "x"])) == nil, "Print mode takes no typed prompt")
        expect(agentOf(job(["claude", "bg-spare", "--bg-spare", "/tmp/x.sock"])) == nil, "Background helper")
        expect(agentOf(job(["claude", "mcp", "list"])) == nil, "Management subcommand")
        expect(agentOf(job(["claude", "auth", "login"])) == nil, "Login")
        expect(agentOf(job(["claude", "remote-control"])) == nil, "Unknown subcommand")
        // `claude attach <id>` opens a background session in this terminal:
        // it is a prompt like any other session.
        expect(agentOf(job(["claude", "attach", "abc"])) == .claude, "an attached session is a prompt")
        expect(agentOf(job(["claude", "agents"])) == nil, "listing sessions is not a prompt")
        expect(agentOf(job(["claude", "logs", "abc"])) == nil, "reading logs is not a prompt")
        expect(agentOf(job(["claude", "--version"])) == nil, "Version")
        expect(agentOf(job(["codex", "app-server"])) == nil, "Desktop app's helper")
        expect(agentOf(job(["codex", "exec", "fix it"])) == nil, "Non-interactive run")
        expect(agentOf(job(["codex", "review"])) == nil, "Review is not a prompt")
        expect(agentOf(job(["codex", "login"])) == nil, "Login")
        // Only argv[0] or the executable name count, never an argument.
        expect(agentOf(job(["node", "/usr/local/bin/claude"], path: "/usr/local/bin/node")) == nil, "Script argument under node")
        expect(agentOf(job(["/bin/bash", "./deploy.sh", "claude"], path: "/bin/bash")) == nil, "Script whose argument is claude")
        expect(agentOf(job(["./deploy.sh", "claude"], path: "/bin/bash")) == nil, "Script whose argument is claude")
        expect(agentOf(job(["claude-monitor"])) == nil, "Other tools with a similar name")
        expect(agentOf(job(["vim", "CLAUDE.md"], path: "/usr/bin/vim")) == nil, "Editing a file named after the agent")
        expect(agentOf(shellJob) == nil, "A shell")

        // Non-interactive flags anywhere, not only before the first positional.
        expect(agentOf(job(["claude", "summarize this repo", "-p"])) == nil, "Print flag after the prompt")
        expect(agentOf(job(["codex", "fix the tests", "--help"])) == nil, "Help flag after the prompt")
        // An unknown flag followed by a value: the value could be read as a prompt.
        expect(agentOf(job(["claude", "--json-schema", "{\"a\": 1}", "-p", "hi"])) == nil, "Unknown value flag in print mode")
        expect(agentOf(job(["claude", "--json-schema", "{\"a\": 1}"])) == nil, "Unknown flag with a value")
        expect(agentOf(job(["claude", "--dangerously-skip-permissions", "--model", "some-model"])) == .claude, "Known flags still parse")
        // Truncated or unreadable argv.
        let eight = ["claude", "--model", "a", "--effort", "b", "--add-dir", "c", "--verbose"]
        expect(agentOf(job(eight, argumentCount: 9)) == nil, "A flag may hide past the argument cap")
        expect(agentOf(job(eight, argumentCount: 8)) == .claude, "All arguments read")
        expect(agentOf(job([], path: codexBinary)) == nil, "Unreadable argv, executable named codex")
        // The executable must be a known install of that agent.
        expect(agentOf(job(["./claude"], path: "/Users/someone/src/sample-app/claude")) == nil, "A binary run from the current directory")
        expect(agentOf(job(["claude"], path: nil)) == nil, "Unknown executable")
        expect(agentOf(job(["claude"], path: "/Users/someone/.claude/local/node_modules/.bin/claude")) == .claude, "Local install")
        expect(agentOf(job(["claude"], path: "/usr/local/bin/claude")) == .claude, "/usr/local/bin")
        expect(agentOf(job(["claude"], path: "/Users/other/.local/share/claude/versions/2.1.300")) == nil, "Another user's install is not ours")
        expect(agentOf(job(["claude"], path: "/Users/someone/.local/share/claude-tools/claude")) == nil, "Look-alike directory")
        expect(agentOf(job(["codex"], path: "/usr/local/lib/node_modules/@openai/codex/vendor/aarch64-apple-darwin/codex/codex")) == .openAI, "Vendored npm binary")
        expect(agentOf(job(["codex"], path: "/Users/someone/tools/codex")) == nil, "Codex outside a known install")
        expect(agentOf(job(["codex"], path: "/Users/someone/.local/share/claude/versions/codex")) == nil, "Codex in Claude's directory")
    }

    private static func testPromptSurfaceCLITruePositives() {
        expect(classify(terminal("✳ Fix the login bug", [claudeJob])) == .claude(.cli), "The only job is Claude Code")
        expect(classify(terminal("anything", [claudeJob])) == .claude(.cli), "Title is not consulted")
        expect(classify(terminal(nil, [claudeJob, job(["claude", "--resume", "x"], pid: 20)])) == .claude(.cli), "Every job is the same agent")
        expect(classify(terminal("✳ Plan", [claudeJob], bundleID: "com.googlecode.iterm2")) == .claude(.cli), "iTerm2")
        expect(classify(terminal("✳ Plan", [claudeJob], bundleID: "com.mitchellh.ghostty")) == .claude(.cli), "Ghostty")
        expect(classify(terminal("anything", [codexJob])) == .openAI(.cli), "The only job is Codex")
        expect(classify(terminal(nil, [codexJob, job(["codex", "resume"], pid: 21)])) == .openAI(.cli), "Every job is Codex")
    }

    private static func testPromptSurfaceCLINearMisses() {
        // Any other foreground job makes the focused tab unknowable, whatever the title says.
        expect(classify(terminal("✳ Refactor parser", [claudeJob, shellJob])) == .none, "Idle marker beside a shell tab")
        expect(classify(terminal("✳ Fix the login bug", [shellJob, claudeJob])) == .none, "Stale marker after Claude Code quit in this tab")
        expect(classify(terminal("claude", [claudeJob, shellJob])) == .none, "Tab renamed claude")
        expect(classify(terminal("~/claude", [claudeJob, shellJob])) == .none, "A directory named claude")
        expect(classify(terminal("⠋ Working | Add tests | sample-app", [codexJob, shellJob])) == .none, "Codex title beside a shell tab")
        expect(classify(terminal("Compare with Claude output | sample-app", [codexJob, claudeJob])) == .none, "Two different agents")
        expect(classify(terminal("sample-app", [codexJob, shellJob])) == .none, "Shell titled like Codex's project")
        expect(classify(terminal("sample-app — -zsh — 80×24", [claudeJob, shellJob])) == .none, "Shell tab next to an agent tab")
        let vim = job(["vim", "CLAUDE.md"], path: "/usr/bin/vim", pid: 30)
        expect(classify(terminal("CLAUDE.md — vim", [vim])) == .none, "Editing CLAUDE.md")
        expect(classify(terminal("CLAUDE.md — vim", [claudeJob, vim])) == .none, "Editing CLAUDE.md beside an agent")
        expect(classify(terminal("deploy", [job(["/bin/bash", "./deploy.sh", "claude"], path: "/bin/bash")])) == .none, "Script with claude as argument")
        expect(classify(terminal("-zsh", [shellJob])) == .none, "Only a shell")
        expect(classify(terminal("✳ Fix the login bug", [shellJob])) == .none, "Stale agent title over a shell")
        expect(classify(terminal("✳ Fix the login bug", [])) == .none, "No jobs")
        expect(classify(terminal("✳ Plan", [claudeJob, job(["claude", "-p", "x"], pid: 22)])) == .none, "One session is in print mode")
        expect(classify(terminal("✳ Plan", [job(["claude", "-p", "x"])])) == .none, "Print mode")
        expect(classify(terminal("Codex", [job(["codex", "app-server"])])) == .none, "Codex helper")
        expect(classify(terminal("auth", [job(["claude", "auth", "login"])])) == .none, "Logging in")
        // Not a terminal app, or no terminal hint.
        var editor = terminal("✳ Plan", [claudeJob], bundleID: "com.microsoft.VSCode")
        expect(classify(editor) == .none, "Editors' integrated terminals are out of scope")
        editor = terminal("✳ Plan", [claudeJob])
        editor.terminal = nil
        expect(classify(editor) == .none, "No terminal hint")
    }

    /// Builds claude.ai URLs from parts.
    private static func claudeSite(_ path: String, scheme: String = "https://") -> String {
        scheme + ["claude", "ai"].joined(separator: ".") + path
    }

    private static func testPromptSurfaceWeb() {
        // Prompt pages.
        let conversation = "/" + "chat" + "/x1"
        for path in ["", "/", "/new", "/new?q=x", conversation, "/project/p1", "/#x"] {
            expect(classify(browser(claudeSite(path))) == .claude(.web), "\(path) is a Claude prompt page")
        }
        expect(classify(browser(claudeSite(conversation, scheme: ""), bundleID: "org.mozilla.firefox")) == .claude(.web), "Scheme-less URL")
        for url in ["https://chatgpt.com", "https://chatgpt.com/", "https://chatgpt.com/?model=x", "https://chatgpt.com/c/abc",
                    "https://chatgpt.com/g/g-abc/c/def", "https://www.chatgpt.com/c/abc", "https://chat.openai.com/c/1",
                    "https://chat.openai.com/"] {
            expect(classify(browser(url, bundleID: "com.apple.Safari")) == .openAI(.web), "\(url) is a ChatGPT prompt page")
        }

        // Same hosts, not a prompt box.
        for path in ["/share/abc", "/public/artifacts/abc", "/login", "/settings", "/settings/profile", "/recents",
                     "/chats", "/projects", "/" + "chat", "/" + "chat" + "/", "/download", "/new/extra",
                     "/project/p1/knowledge", "/" + "chat" + "/x1/share"] {
            expect(classify(browser(claudeSite(path))) == .none, "\(path) is not a Claude prompt page")
        }
        for url in ["https://chatgpt.com/share/abc", "https://chatgpt.com/auth/login", "https://chatgpt.com/gpts",
                    "https://chatgpt.com/settings", "https://chatgpt.com/c/", "https://chat.openai.com/auth/login",
                    "https://chatgpt.com/g/g-abc/about", "https://chatgpt.com/g/g-abc/c", "https://chatgpt.com/c/abc/share"] {
            expect(classify(browser(url)) == .none, "\(url) is not a ChatGPT prompt page")
        }

        // Other sites, titles, and non-browser apps.
        expect(classify(browser("https://en.wikipedia.org/wiki/Claude_Monet", title: "Claude Monet - Wikipedia")) == .none, "A page about Claude Monet")
        expect(classify(browser(nil, title: "Claude")) == .none, "Never from a title alone")
        expect(classify(browser(nil, title: "ChatGPT - Google Chrome")) == .none, "Never from a title alone")
        expect(classify(browser("https://github.com/openai/codex", title: "openai/codex: Lightweight coding agent")) == .none, "GitHub page about Codex")
        expect(classify(browser("https://gemini.google.com/app")) == .none, "Gemini")
        expect(classify(browser("https://www.perplexity.ai/")) == .none, "Perplexity")
        expect(classify(browser("https://www.anthropic.com/claude")) == .none, "Marketing page")
        expect(classify(browser("https://openai.com/codex/")) == .none, "Marketing page")
        expect(classify(browser(claudeSite(".example.com/"))) == .none, "Look-alike host")
        expect(classify(browser("https://example.com/?next=" + claudeSite("", scheme: ""))) == .none, "Host only, not the query")
        expect(classify(browser(claudeSite(".html", scheme: "file:///Users/someone/"))) == .none, "File URL")
        expect(classify(browser(claudeSite("/", scheme: "ftp://"))) == .none, "Not http(s)")
        expect(classify(browser(claudeSite("/new"), bundleID: "com.example.notes")) == .none, "URL from a non-browser")
    }

    private static func testPromptSurfaceApps() {
        func app(_ bundleID: String) -> WindowContextSnapshot {
            WindowContextSnapshot(appName: "App", bundleIdentifier: bundleID, processIdentifier: 300, windowTitle: "Window")
        }
        expect(classify(app("com.anthropic.claudefordesktop")) == .claude(.app), "Claude desktop")
        expect(classify(app("com.openai.chat")) == .openAI(.app), "ChatGPT desktop")
        expect(classify(app("com.openai.codex")) == .openAI(.app), "Codex desktop")
        expect(classify(app("com.anthropic.other")) == .none, "Unknown vendor app")
        expect(classify(app("com.openai.chat.helper")) == .none, "Prefix is not a match")
        expect(classify(WindowContextSnapshot()) == .none, "Empty snapshot")
    }

    // MARK: Caret text and capture budget

    private static func testCaretTextBeforeCaret() {
        expectEqual(CaretText.textBeforeCaret(value: "Hello world", selectionLocation: 11), "Hello world")
        expectEqual(CaretText.textBeforeCaret(value: "Hello world", selectionLocation: 5), "Hello")
        expectEqual(CaretText.textBeforeCaret(value: "Hello world", selectionLocation: 99), "Hello world")
        expect(CaretText.textBeforeCaret(value: "Hello", selectionLocation: 0) == nil, "Caret at start")
        expect(CaretText.textBeforeCaret(value: "   \n", selectionLocation: 4) == nil, "Whitespace only")
        let long = String(repeating: "a", count: 300) + "END"
        expectEqual(CaretText.textBeforeCaret(value: long, selectionLocation: 303)?.count ?? 0, CaretText.defaultLimit)
        expect(CaretText.textBeforeCaret(value: long, selectionLocation: 303)?.hasSuffix("END") == true, "Keeps the text nearest the caret")
        // Never split a surrogate pair: UTF-16 offset 3 is inside the emoji.
        expectEqual(CaretText.textBeforeCaret(value: "ab\u{1F600}cd", selectionLocation: 3), "ab")
        expect(CaretText.isSecure(role: "AXTextField", subrole: "AXSecureTextField"), "Secure subrole")
        expect(CaretText.isSecure(role: "AXSecureTextField", subrole: nil), "Secure role")
        expect(!CaretText.isSecure(role: "AXTextArea", subrole: nil), "Plain text area")
    }

    private static func testCaretTextSelectionRange() {
        // A convenience space after the dictation is included in the selection.
        let range = CaretText.rangeSelectingTextBeforeCaret(
            value: "Hello world. ", selectionLocation: 13, selectionLength: 0, matching: "world."
        )
        expect(range?.location == 6 && range?.length == 7, "Expected (6, 7), got \(String(describing: range))")
        let exact = CaretText.rangeSelectingTextBeforeCaret(
            value: "Hello world.", selectionLocation: 12, selectionLength: 0, matching: " world. "
        )
        expect(exact?.location == 6 && exact?.length == 6, "Target is trimmed; got \(String(describing: exact))")
        expect(CaretText.rangeSelectingTextBeforeCaret(value: "Hello world.", selectionLocation: 12, selectionLength: 3, matching: "world.") == nil, "Existing selection")
        expect(CaretText.rangeSelectingTextBeforeCaret(value: "Hello world.", selectionLocation: 12, selectionLength: 0, matching: "planet.") == nil, "Text changed")
        expect(CaretText.rangeSelectingTextBeforeCaret(value: "Hello world.", selectionLocation: 5, selectionLength: 0, matching: "world.") == nil, "Caret moved")
        expect(CaretText.rangeSelectingTextBeforeCaret(value: "Hi", selectionLocation: 2, selectionLength: 0, matching: "  ") == nil, "Blank target")
        expect(CaretText.rangeSelectingTextBeforeCaret(value: "Hi", selectionLocation: 2, selectionLength: 0, matching: "Oh, Hi") == nil, "Target longer than text")
        expect(CaretText.rangeSelectingTextBeforeCaret(value: "Hi", selectionLocation: 9, selectionLength: 0, matching: "Hi") == nil, "Caret out of range")
    }

    private static func testWindowTitleFlattening() {
        expectEqual(CaretText.flattened("  Notes\nDraft \n"), "Notes Draft")
        expect(CaretText.flattened(" \n ") == nil, "Blank title")
        expect(CaretText.flattened(nil) == nil, "Missing title")
    }

    private static func testCaptureBudget() {
        expectEqual(CaptureBudget.timeout(remaining: 0.15, perCall: 0.05), Float(0.05))
        expectEqual(CaptureBudget.timeout(remaining: 0.02, perCall: 0.05), Float(0.02))
        expect(CaptureBudget.timeout(remaining: 0.001, perCall: 0.05) == nil, "Deadline passed")
        expect(CaptureBudget.timeout(remaining: -1, perCall: 0.05) == nil, "Deadline passed")
        expect(CaptureBudget.looksLikeTimeout(elapsed: 0.049, timeout: 0.05), "Took the whole timeout")
        expect(!CaptureBudget.looksLikeTimeout(elapsed: 0.001, timeout: 0.05), "Fast failure is not a hang")
    }

    // MARK: AppContext adapter

    private static func testAppContextFromSnapshot() {
        let snapshot = WindowContextSnapshot(
            complete: true,
            appName: "Browser",
            bundleIdentifier: "com.google.Chrome",
            processIdentifier: 42,
            windowTitle: "Quarterly plan - Google Chrome",
            documentURL: "https://example.com/plan",
            pageTitle: "Quarterly plan",
            selectedText: "  some\nselected text ",
            textBeforeCaret: "I think we should",
            selectionKnown: true
        )
        let context = AppContextService.appContext(from: snapshot)
        expectEqual(context.appName, "Browser")
        expectEqual(context.bundleIdentifier, "com.google.Chrome")
        expectEqual(context.windowTitle, "Quarterly plan - Google Chrome")
        expectEqual(context.selectedText, "some selected text")
        expectEqual(context.textBeforeCaret, "I think we should")
        expectEqual(context.documentURL, "https://example.com/plan")
        expect(context.windowContext == snapshot, "AppContext must carry the snapshot for PromptSurface")
        expect(context.currentActivity.contains("Browser"), "Activity names the app")

        let selection = AppContextService.selectionSnapshot(from: snapshot)
        expectEqual(selection.selectedText, "  some\nselected text ")
        expectEqual(selection.windowTitle, "Quarterly plan - Google Chrome")

        // No window title: fall back to the app name, as before.
        var untitled = snapshot
        untitled.windowTitle = nil
        expectEqual(AppContextService.appContext(from: untitled).windowTitle, "Browser")
        expectEqual(AppContextService.selectionSnapshot(from: untitled).windowTitle, "Browser")

        // The selection snapshot says whether the selection was really read.
        expect(AppContextService.selectionSnapshot(from: snapshot).complete, "Answered selection is complete")
        var unread = snapshot
        unread.selectedText = nil
        unread.selectionKnown = false
        unread.complete = false
        expect(!AppContextService.selectionSnapshot(from: unread).complete, "Unread selection is incomplete")

        // An incomplete capture with no title leaves the title unknown
        // instead of guessing the app name (which changes the writing
        // context and breaks the history window match).
        var timedOut = untitled
        timedOut.complete = false
        expect(AppContextService.appContext(from: timedOut).windowTitle == nil, "Unknown title stays unknown")
        expectEqual(AppContextService.appContext(from: timedOut).appName, "Browser")

        // No frontmost app at all.
        let unknown = AppContextService.appContext(from: WindowContextSnapshot())
        expect(unknown.appName == nil && unknown.windowTitle == nil, "Unknown app has no identity")
        expectEqual(unknown.currentActivity, "You are dictating in an unrecognized context.")

        // The stop-time fallback keeps identity, title and URL but never text.
        let fallback = AppContextService.windowOnlyContext(from: snapshot, currentActivity: "fallback")
        expectEqual(fallback.windowTitle, "Quarterly plan - Google Chrome")
        expectEqual(fallback.documentURL, "https://example.com/plan")
        expect(fallback.selectedText == nil && fallback.textBeforeCaret == nil, "Fallback carries no text")
        expectEqual(fallback.currentActivity, "fallback")
        expectEqual(AppContextService.windowOnlyContext(from: untitled, currentActivity: "x").windowTitle, nil)
    }

    // MARK: URL-scoped context packs

    private static func testDocumentURLForContextPacks() {
        let snapshot = WindowContextSnapshot(
            capturedAt: Date(timeIntervalSince1970: 1_000),
            bundleIdentifier: "org.mozilla.firefox",
            processIdentifier: 7,
            documentURL: "tracker.example.com/team/issue-1"
        )
        let now = Date(timeIntervalSince1970: 1_060)
        expectEqual(AppContextService.documentURL(from: snapshot, forBundleID: "org.mozilla.firefox", now: now), "tracker.example.com/team/issue-1")
        expect(AppContextService.documentURL(from: snapshot, forBundleID: "com.google.Chrome", now: now) == nil, "Another app's URL never applies")
        expect(AppContextService.documentURL(from: snapshot, forBundleID: nil, now: now) == nil, "Unknown app")
        expect(AppContextService.documentURL(from: nil, forBundleID: "org.mozilla.firefox", now: now) == nil, "No capture yet")
        let stale = Date(timeIntervalSince1970: 1_000 + AppContextService.documentURLMaxAge + 1)
        expect(AppContextService.documentURL(from: snapshot, forBundleID: "org.mozilla.firefox", now: stale) == nil, "Stale capture")

        // A scheme-less address-bar URL still activates a URL-scoped pack.
        let tracker = ContextPack(id: "tracker", name: "Tracker", terms: ["backlog"], urlPatterns: ["*.example.com"])
        let packs = PackResolver.packs(forApp: "org.mozilla.firefox", url: "tracker.example.com/team/issue-1", enabledPacks: [tracker])
        expectEqual(packs.map(\.id), ["tracker"])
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
