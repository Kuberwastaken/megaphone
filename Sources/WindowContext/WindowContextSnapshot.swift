import Foundation

/// What was in front of the user at one moment: the frontmost app, its
/// focused window, the page a browser shows, what a terminal is running, and
/// the text around the caret. Produced by `WindowContextProvider`; every
/// consumer reads this plain value instead of making its own Accessibility
/// calls. Fields are nil when unknown, and `complete` is false when a read
/// timed out or the capture deadline passed, so a nil may mean "didn't get
/// to it" rather than "isn't there".
struct WindowContextSnapshot: Sendable, Equatable {
    var capturedAt: Date
    /// False when any read timed out or the overall deadline passed.
    var complete: Bool
    var appName: String?
    var bundleIdentifier: String?
    var processIdentifier: pid_t?
    /// The focused window's title, trimmed and flattened to one line.
    var windowTitle: String?
    /// The URL a browser reports for the focused window's page (from
    /// `AXDocument`), or, for browsers without it, the address-bar text,
    /// which usually omits the scheme. Only read for known browsers.
    var documentURL: String?
    /// The page's own title: the window title without the browser's name.
    var pageTitle: String?
    /// Set only when the frontmost app is a known terminal.
    var terminal: TerminalHint?
    /// Selected text exactly as the app reported it (not trimmed).
    var selectedText: String?
    /// Up to a few hundred characters before the caret in the focused
    /// editable element; never read from secure fields.
    var textBeforeCaret: String?

    init(
        capturedAt: Date = Date(),
        complete: Bool = true,
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        processIdentifier: pid_t? = nil,
        windowTitle: String? = nil,
        documentURL: String? = nil,
        pageTitle: String? = nil,
        terminal: TerminalHint? = nil,
        selectedText: String? = nil,
        textBeforeCaret: String? = nil
    ) {
        self.capturedAt = capturedAt
        self.complete = complete
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.windowTitle = windowTitle
        self.documentURL = documentURL
        self.pageTitle = pageTitle
        self.terminal = terminal
        self.selectedText = selectedText
        self.textBeforeCaret = textBeforeCaret
    }
}

/// What a terminal app is running. Which tab is focused cannot be known
/// without AppleScript, so this carries the focused window's title plus
/// the foreground job of every tty under the terminal app; consumers must
/// combine the two and stay unsure when they disagree.
struct TerminalHint: Sendable, Equatable {
    var windowTitle: String?
    var foregroundJobs: [TerminalJob]
}

/// The foreground job of one tty: the root of its foreground process group.
struct TerminalJob: Sendable, Equatable {
    var pid: pid_t
    /// From `proc_pidpath`; for native CLIs this can be a versioned file
    /// whose name says nothing about the tool.
    var executablePath: String?
    /// argv, argv[0] first, capped in count and length.
    var arguments: [String]
    /// The job's current directory, when it could be read cheaply.
    var workingDirectory: String?

    var argv0: String? { arguments.first }

    /// A short name for the job: argv[0]'s file name ("-zsh" → "zsh"), else
    /// the executable's file name.
    var name: String {
        if let argv0, !argv0.isEmpty {
            var base = (argv0 as NSString).lastPathComponent
            if base.hasPrefix("-") { base.removeFirst() }
            if !base.isEmpty { return base }
        }
        return executablePath.map { ($0 as NSString).lastPathComponent } ?? ""
    }
}

/// Bundle IDs of apps the context code treats specially.
enum KnownApps {
    static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable", "dev.warp.Warp", "dev.warp.Warp-Preview",
        "net.kovidgoyal.kitty",
        "org.alacritty", "io.alacritty",
        "com.github.wez.wezterm",
    ]

    static let browserBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "company.thebrowser.Browser",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "com.kagi.kagimacOS",
        "app.zen-browser.zen",
    ]

    static func isTerminal(_ bundleID: String?) -> Bool {
        bundleID.map(terminalBundleIDs.contains) ?? false
    }

    static func isBrowser(_ bundleID: String?) -> Bool {
        bundleID.map(browserBundleIDs.contains) ?? false
    }
}
