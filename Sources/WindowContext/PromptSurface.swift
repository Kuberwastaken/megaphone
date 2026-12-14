import Foundation

/// Answers one question about a `WindowContextSnapshot`: is the user, with
/// certainty, typing a prompt to an Anthropic Claude product or to an
/// OpenAI Codex/ChatGPT product? A wrong "yes" is much worse than a missed
/// one, so every rule demands direct evidence and anything ambiguous is
/// `.none`. Pure: it reads only the snapshot.
enum PromptSurface: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// A coding-agent CLI in a terminal.
        case cli
        /// The vendor's chat site in a browser.
        case web
        /// The vendor's desktop app.
        case app
    }

    enum Vendor: Equatable, Sendable {
        case claude
        case openAI
    }

    case claude(Kind)
    case openAI(Kind)
    case none

    static func classify(_ snapshot: WindowContextSnapshot) -> PromptSurface {
        guard let bundleID = snapshot.bundleIdentifier else { return .none }
        if let vendor = appVendors[bundleID] {
            return surface(vendor, .app)
        }
        if KnownApps.isBrowser(bundleID) {
            return webSurface(documentURL: snapshot.documentURL)
        }
        if KnownApps.isTerminal(bundleID), let hint = snapshot.terminal {
            return cliSurface(hint: hint, windowTitle: snapshot.windowTitle ?? hint.windowTitle)
        }
        return .none
    }

    // MARK: Desktop apps

    private static let appVendors: [String: Vendor] = [
        "com.anthropic.claudefordesktop": .claude,
        "com.openai.chat": .openAI,
        "com.openai.codex": .openAI,
    ]

    // MARK: Web

    /// Exact hosts only. Never decided from a window title: "Claude Monet"
    /// and a GitHub page about Codex are not prompt boxes.
    private static let webVendors: [String: Vendor] = [
        "claude.ai": .claude,
        "chatgpt.com": .openAI,
        "www.chatgpt.com": .openAI,
        "chat.openai.com": .openAI,
    ]

    private static func webSurface(documentURL: String?) -> PromptSurface {
        guard let documentURL else { return .none }
        let lowered = documentURL.lowercased()
        if lowered.contains("://"), !(lowered.hasPrefix("https://") || lowered.hasPrefix("http://")) {
            return .none
        }
        guard let host = BrowserURL.host(of: documentURL), let vendor = webVendors[host] else { return .none }
        return surface(vendor, .web)
    }

    // MARK: CLI

    private static let jsRuntimes: Set<String> = ["node", "bun", "deno"]
    private static let cliVendors: [String: Vendor] = ["claude": .claude, "codex": .openAI]

    /// Subcommands and flags that run without an interactive prompt.
    private static let claudeNonInteractiveSubcommands: Set<String> = [
        "mcp", "config", "doctor", "update", "install", "migrate-installer", "setup-token", "plugin", "plugins",
    ]
    private static let claudeNonInteractiveFlags: Set<String> = ["-p", "--print", "-v", "--version", "-h", "--help"]
    private static let codexNonInteractiveSubcommands: Set<String> = [
        "exec", "e", "app-server", "mcp", "mcp-server", "login", "logout", "apply", "a", "completion", "debug",
        "proto", "sandbox", "cloud-tasks", "responses-api-proxy", "generate-ts", "features",
    ]
    private static let codexNonInteractiveFlags: Set<String> = ["-h", "--help", "-V", "--version"]

    /// Which coding agent a terminal job is, when it is an interactive
    /// session of one. Identified by argv[0] or the executable's file name,
    /// or by the script name when a JS runtime runs it (npm installs).
    static func agent(of job: TerminalJob) -> Vendor? {
        let argv0Name = job.argv0.map(fileName) ?? ""
        let executableName = job.executablePath.map(fileName) ?? ""

        var vendor: Vendor?
        var subArguments: ArraySlice<String> = job.arguments.dropFirst()
        if let match = cliVendors[argv0Name] ?? cliVendors[executableName] {
            vendor = match
        } else if jsRuntimes.contains(argv0Name) || jsRuntimes.contains(executableName),
                  job.arguments.count >= 2 {
            var script = fileName(job.arguments[1])
            for suffix in [".js", ".mjs", ".cjs"] where script.hasSuffix(suffix) {
                script.removeLast(suffix.count)
            }
            vendor = cliVendors[script]
            subArguments = job.arguments.dropFirst(2)
        }
        guard let vendor else { return nil }

        let first = subArguments.first ?? ""
        switch vendor {
        case .claude:
            if first.hasPrefix("bg-") || claudeNonInteractiveSubcommands.contains(first) { return nil }
            if subArguments.contains(where: claudeNonInteractiveFlags.contains) { return nil }
        case .openAI:
            if codexNonInteractiveSubcommands.contains(first) { return nil }
            if subArguments.contains(where: codexNonInteractiveFlags.contains) { return nil }
        }
        return vendor
    }

    /// The focused tab cannot be identified, so an agent counts only when
    /// every foreground job in the terminal app is that agent, or the window
    /// title points at it and names none of the other jobs.
    private static func cliSurface(hint: TerminalHint, windowTitle: String?) -> PromptSurface {
        let jobs = hint.foregroundJobs
        guard !jobs.isEmpty else { return .none }
        let vendors = jobs.map(agent(of:))
        let present = Set(vendors.compactMap { $0 })
        guard !present.isEmpty else { return .none }

        let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tokens = titleTokens(title)
        let otherJobNames = Set(zip(jobs, vendors).compactMap { job, vendor in
            vendor == nil ? job.name.lowercased() : nil
        }).filter { !$0.isEmpty }
        let titleNamesAnotherJob = !tokens.isDisjoint(with: otherJobNames)

        let confirmed = present.filter { vendor in
            if vendors.allSatisfy({ $0 == vendor }) { return true }
            guard !titleNamesAnotherJob else { return false }
            switch vendor {
            case .claude:
                return titleLooksLikeClaudeCode(title, tokens: tokens)
            case .openAI:
                let directories = zip(jobs, vendors).compactMap { job, jobVendor in
                    jobVendor == .openAI ? job.workingDirectory : nil
                }
                return titleLooksLikeCodex(title, tokens: tokens, workingDirectories: directories)
            }
        }
        guard confirmed.count == 1, let vendor = confirmed.first else { return .none }
        return surface(vendor, .cli)
    }

    /// Claude Code titles start with "✳ " when idle and a rotating
    /// half-circle while working, or the terminal shows the job name.
    private static func titleLooksLikeClaudeCode(_ title: String, tokens: Set<String>) -> Bool {
        let markers: [Character] = ["✳", "◐", "◑", "◒", "◓"]
        if let first = title.first, markers.contains(first), title.dropFirst().first == " " {
            return true
        }
        return tokens.contains("claude")
    }

    /// Codex titles are "<activity> | <thread> | <project>", the project
    /// being its working directory's name, with a braille spinner in front
    /// while it works.
    private static func titleLooksLikeCodex(_ title: String, tokens: Set<String>, workingDirectories: [String]) -> Bool {
        let projects = Set(workingDirectories.map { fileName($0).lowercased() }.filter { !$0.isEmpty && $0 != "/" })
        guard !projects.isEmpty else { return false }
        let segments = title.components(separatedBy: " | ")
        if segments.count >= 2, var last = segments.last {
            for separator in [" — ", " – ", " - "] {
                if let range = last.range(of: separator) { last = String(last[..<range.lowerBound]) }
            }
            if projects.contains(last.trimmingCharacters(in: .whitespaces).lowercased()) { return true }
        }
        if let scalar = title.unicodeScalars.first, (0x2801...0x28FF).contains(scalar.value),
           title.unicodeScalars.dropFirst().first == " ",
           !tokens.isDisjoint(with: projects) {
            return true
        }
        return false
    }

    /// Lowercased words of a title. Only spaces and title punctuation split
    /// words; "-", ".", "/" and "_" do not, so "CLAUDE.md" and "~/claude-x"
    /// never read as "claude". A leading "-" (login shells: "-zsh") is
    /// dropped.
    private static func titleTokens(_ title: String) -> Set<String> {
        let splitters = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "|—–()[]{}:,;\"'“”‘’<>"))
        return Set(title.lowercased().components(separatedBy: splitters).compactMap { token in
            var token = Substring(token)
            while token.hasPrefix("-") { token = token.dropFirst() }
            return token.isEmpty ? nil : String(token)
        })
    }

    private static func fileName(_ path: String) -> String {
        var name = (path as NSString).lastPathComponent
        while name.hasPrefix("-") { name.removeFirst() }
        return name
    }

    private static func surface(_ vendor: Vendor, _ kind: Kind) -> PromptSurface {
        switch vendor {
        case .claude: return .claude(kind)
        case .openAI: return .openAI(kind)
        }
    }
}
