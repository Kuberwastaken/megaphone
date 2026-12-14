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

    /// `homeDirectory` locates per-user CLI installs (`~/.local/share/claude`).
    static func classify(_ snapshot: WindowContextSnapshot, homeDirectory: String = NSHomeDirectory()) -> PromptSurface {
        guard let bundleID = snapshot.bundleIdentifier else { return .none }
        if let vendor = appVendors[bundleID] {
            return surface(vendor, .app)
        }
        if KnownApps.isBrowser(bundleID) {
            return webSurface(documentURL: snapshot.documentURL)
        }
        if KnownApps.isTerminal(bundleID), let hint = snapshot.terminal {
            return cliSurface(hint: hint, homeDirectory: homeDirectory)
        }
        return .none
    }

    // MARK: Desktop apps

    /// By bundle ID alone, so any text field in these apps counts (a
    /// settings field or search box too, not only the prompt box).
    private static let appVendors: [String: Vendor] = [
        "com.anthropic.claudefordesktop": .claude,
        "com.openai.chat": .openAI,
        "com.openai.codex": .openAI,
    ]

    // MARK: Web

    /// Exact hosts, and on them only the pages that hold a prompt box.
    /// Never decided from a window title: "Claude Monet" and a GitHub page
    /// about Codex are not prompt boxes, and neither are shared
    /// conversations, login or settings pages on the vendor's own host.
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
        guard let host = BrowserURL.host(of: documentURL), let vendor = webVendors[host],
              let path = BrowserURL.path(of: documentURL),
              isPromptPage(path: path, vendor: vendor) else { return .none }
        return surface(vendor, .web)
    }

    /// The Claude site: the root, `/new`, `/chat/<id>`, `/project/<id>`.
    /// ChatGPT: the root, `/c/<id>`, `/g/<id>`, `/g/<id>/c/<id>`. Pages
    /// under those (a project's knowledge, a GPT's about page) are not.
    static func isPromptPage(path: String, vendor: Vendor) -> Bool {
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = segments.first else { return true }
        switch vendor {
        case .claude:
            if first == "new" { return segments.count == 1 }
            return ["chat", "project"].contains(first) && segments.count == 2
        case .openAI:
            if first == "c" { return segments.count == 2 }
            guard first == "g" else { return false }
            return segments.count == 2 || (segments.count == 4 && segments[2] == "c")
        }
    }

    // MARK: CLI

    private static let cliVendors: [String: Vendor] = ["claude": .claude, "codex": .openAI]

    private struct CLIGrammar {
        /// Flags followed by a separate value ("--model opus").
        let valueFlags: Set<String>
        /// Flags known to take no value. Any other flag followed by a
        /// non-flag argument is ambiguous (value or prompt?) and fails safe.
        let booleanFlags: Set<String>
        /// Flags that mean no interactive prompt.
        let nonInteractiveFlags: Set<String>
        /// One-word positionals known to start an interactive session.
        let interactiveSubcommands: Set<String>
    }

    private static let grammars: [Vendor: CLIGrammar] = [
        .claude: CLIGrammar(
            valueFlags: [
                "--model", "--fallback-model", "--effort", "-r", "--resume", "--session-id", "--add-dir", "--permission-mode",
                "--allowedTools", "--allowed-tools", "--disallowedTools", "--disallowed-tools", "--mcp-config",
                "--system-prompt", "--append-system-prompt", "--settings", "--setting-sources", "--agents",
                "--agent", "--plugin-dir", "--output-format", "--input-format", "--max-turns", "--debug-file",
            ],
            booleanFlags: [
                "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "-c", "--continue",
                "--verbose", "-d", "--debug", "--ide", "--strict-mcp-config", "--fork-session", "--chrome",
                "--no-chrome",
            ],
            nonInteractiveFlags: ["-p", "--print", "-v", "--version", "-h", "--help"],
            // `attach <id>` opens a background session in this terminal.
            interactiveSubcommands: ["attach"]
        ),
        .openAI: CLIGrammar(
            valueFlags: [
                "-m", "--model", "-c", "--config", "-p", "--profile", "-s", "--sandbox", "-a", "--ask-for-approval",
                "-C", "--cd", "-i", "--image", "--add-dir", "--local-provider",
            ],
            booleanFlags: ["--oss", "--search", "--full-auto", "--dangerously-bypass-approvals-and-sandbox", "--last"],
            nonInteractiveFlags: ["-h", "--help", "-V", "--version"],
            interactiveSubcommands: ["resume"]
        ),
    ]

    /// Which coding agent a terminal job is, when it is certainly an
    /// interactive session of one:
    /// - argv[0] or the executable's file name is `claude`/`codex`, never an
    ///   argument (so `node …/claude` and `./deploy.sh claude` don't count);
    /// - the executable lives in a known install location for that agent
    ///   (a binary run from a project directory doesn't count);
    /// - every argument was read, none is a non-interactive flag
    ///   (`-p`, `--help`…) wherever it appears, and no unknown flag is
    ///   followed by something that might be its value;
    /// - the first positional is absent, a multi-word initial prompt, or a
    ///   subcommand known to be interactive. Anything else is not a prompt.
    static func agent(of job: TerminalJob, homeDirectory: String = NSHomeDirectory()) -> Vendor? {
        let argv0Name = job.argv0.map(fileName) ?? ""
        let executableName = job.executablePath.map(fileName) ?? ""
        guard let vendor = cliVendors[argv0Name] ?? cliVendors[executableName],
              let grammar = grammars[vendor],
              job.argumentsComplete,
              let executable = job.executablePath,
              isKnownInstall(executable, of: vendor, homeDirectory: homeDirectory) else { return nil }

        let arguments = Array(job.arguments.dropFirst())
        if arguments.contains(where: grammar.nonInteractiveFlags.contains) { return nil }

        var index = 0
        var firstPositional: String?
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if argument == "--" {
                firstPositional = index < arguments.count ? arguments[index] : nil
                break
            }
            guard argument.hasPrefix("-") else {
                firstPositional = argument
                break
            }
            let next = index < arguments.count ? arguments[index] : nil
            let nextIsValue = next.map { !$0.hasPrefix("-") } ?? false
            if argument.contains("=") || grammar.booleanFlags.contains(argument) { continue }
            if grammar.valueFlags.contains(argument) {
                if nextIsValue { index += 1 }
                continue
            }
            // Unknown flag: harmless alone, ambiguous before a non-flag.
            if nextIsValue { return nil }
        }
        guard let firstPositional else { return vendor }
        if firstPositional.contains(where: \.isWhitespace) { return vendor }
        return grammar.interactiveSubcommands.contains(firstPositional) ? vendor : nil
    }

    /// Where each agent's CLI is installed: Claude Code's native install
    /// (`~/.local/share/claude/`) or local install (`~/.claude/local/`),
    /// Codex's vendored binary inside an `@openai/codex` package, or a
    /// Homebrew prefix for either.
    static func isKnownInstall(_ path: String, of vendor: Vendor, homeDirectory: String) -> Bool {
        let standardized = (path as NSString).standardizingPath
        let home = (homeDirectory as NSString).standardizingPath
        let homebrew = ["/opt/homebrew/", "/usr/local/"]
        switch vendor {
        case .claude:
            let prefixes = [home + "/.local/share/claude/", home + "/.claude/local/"] + homebrew
            return prefixes.contains { standardized.hasPrefix($0) }
        case .openAI:
            return standardized.contains("/node_modules/@openai/codex/")
                || homebrew.contains { standardized.hasPrefix($0) }
        }
    }

    /// The focused tab cannot be identified, and titles go stale or
    /// coincide, so a CLI counts only when every foreground job under the
    /// terminal app is an interactive session of that same agent.
    private static func cliSurface(hint: TerminalHint, homeDirectory: String) -> PromptSurface {
        let vendors = hint.foregroundJobs.map { agent(of: $0, homeDirectory: homeDirectory) }
        guard let first = vendors.first, let vendor = first,
              vendors.allSatisfy({ $0 == vendor }) else { return .none }
        return surface(vendor, .cli)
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
