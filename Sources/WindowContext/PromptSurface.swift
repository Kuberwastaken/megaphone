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
            return cliSurface(hint: hint)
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

    /// claude.ai: the root, `/new`, `/chat/<id>`, `/project/<id>`.
    /// ChatGPT: the root, `/c/<id>`, `/g/<id>…`.
    static func isPromptPage(path: String, vendor: Vendor) -> Bool {
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = segments.first else { return true }
        switch vendor {
        case .claude:
            if first == "new" { return segments.count == 1 }
            return ["chat", "project"].contains(first) && segments.count >= 2
        case .openAI:
            return ["c", "g"].contains(first) && segments.count >= 2
        }
    }

    // MARK: CLI

    private static let cliVendors: [String: Vendor] = ["claude": .claude, "codex": .openAI]

    private struct CLIGrammar {
        /// Flags followed by a separate value ("--model opus").
        let valueFlags: Set<String>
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
            nonInteractiveFlags: ["-p", "--print", "-v", "--version", "-h", "--help"],
            // `attach <id>` opens a background session in this terminal.
            interactiveSubcommands: ["attach"]
        ),
        .openAI: CLIGrammar(
            valueFlags: [
                "-m", "--model", "-c", "--config", "-p", "--profile", "-s", "--sandbox", "-a", "--ask-for-approval",
                "-C", "--cd", "-i", "--image", "--add-dir", "--local-provider",
            ],
            nonInteractiveFlags: ["-h", "--help", "-V", "--version"],
            interactiveSubcommands: ["resume"]
        ),
    ]

    /// Which coding agent a terminal job is, when it is certainly an
    /// interactive session of one. Identified only by argv[0] or the
    /// executable's file name, never by an argument (so `node …/claude` and
    /// `./deploy.sh claude` don't count). The first positional argument must
    /// be absent, a multi-word initial prompt, or a subcommand known to be
    /// interactive; anything else (`auth`, `mcp`, `exec`, `review`, an
    /// unknown word) is treated as not a prompt.
    static func agent(of job: TerminalJob) -> Vendor? {
        let argv0Name = job.argv0.map(fileName) ?? ""
        let executableName = job.executablePath.map(fileName) ?? ""
        guard let vendor = cliVendors[argv0Name] ?? cliVendors[executableName],
              let grammar = grammars[vendor] else { return nil }

        var arguments = job.arguments.dropFirst()[...]
        var firstPositional: String?
        while let argument = arguments.popFirst() {
            if grammar.nonInteractiveFlags.contains(argument) { return nil }
            if argument == "--" {
                firstPositional = arguments.first
                break
            }
            if argument.hasPrefix("-") {
                if grammar.valueFlags.contains(argument), let next = arguments.first, !next.hasPrefix("-") {
                    arguments.removeFirst()
                }
                continue
            }
            firstPositional = argument
            break
        }
        guard let firstPositional else { return vendor }
        if firstPositional.contains(where: \.isWhitespace) { return vendor }
        return grammar.interactiveSubcommands.contains(firstPositional) ? vendor : nil
    }

    /// The focused tab cannot be identified, and titles go stale or
    /// coincide, so a CLI counts only when every foreground job under the
    /// terminal app is an interactive session of that same agent.
    private static func cliSurface(hint: TerminalHint) -> PromptSurface {
        let vendors = hint.foregroundJobs.map(agent(of:))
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
