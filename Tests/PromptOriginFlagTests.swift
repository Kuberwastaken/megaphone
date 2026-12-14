import Foundation

enum PromptOriginFlagTests {
    static func run() {
        testEachVendorGetsItsOwnFlag()
        testOnlyCleanedDictationIsMarked()
        testTargetNeedsAPromptSurfaceAtPasteTime()
        testSwitchingAwayBeforeThePasteMeansNoFlag()
        testWebAndAppNeedThePromptBoxFocused()
        testTerminalNeedsNoFocusedField()
        testShellAndMemoryLinesAreNotPrompts()
        testFlagIsAppendedOncePerPrompt()
        testTheWholeFieldSaysWhetherThePromptIsFlagged()
        testAnEmptyFieldIsANewPrompt()
        testTerminalTextCanOnlySayAlreadyFlagged()
        testANewPromptAfterAPauseIsFlaggedAgain()
        testSubmittingStartsANewPrompt()
        testATerminalTitleDoesNotStartANewPrompt()
        testDifferentAppsAreIndependent()
        testWhatIsPastedWhenTheMomentComes()
        testNothingIsAddedToEmptyText()
        testFlaggedTextIsRecognised()
        testMarkersAreRemovedFromText()
        testReplacementKeepsTheFlag()
        testSettingDefaultsOn()
    }

    private static let start = Date(timeIntervalSinceReferenceDate: 2_000_000)
    private static let home = "/Users/sam"
    private static let claudeMarker = #"{"text_not_typed":true}"#
    private static let openAIMarker = #"{"codex_app_used_dictation":"true"}"#

    // MARK: Snapshots

    private static func terminal(title: String = "✳ Fix the tests", jobs: [[String]] = [["claude"]], pid: Int32 = 100,
                                 textBeforeCaret: String? = nil, role: String? = "AXTextArea") -> WindowContextSnapshot {
        var snapshot = WindowContextSnapshot()
        snapshot.bundleIdentifier = "com.googlecode.iterm2"
        snapshot.processIdentifier = pid
        snapshot.windowTitle = title
        snapshot.textBeforeCaret = textBeforeCaret
        snapshot.focusedRole = role
        snapshot.terminal = TerminalHint(windowTitle: title, foregroundJobs: jobs.enumerated().map { index, arguments in
            let executable: String? = switch arguments.first {
            case "claude": "\(home)/.local/share/claude/versions/2.1.0"
            default: "/bin/\(arguments.first ?? "sh")"
            }
            return TerminalJob(pid: Int32(500 + index), executablePath: executable, arguments: arguments,
                               workingDirectory: nil, argumentCount: arguments.count)
        })
        return snapshot
    }

    private static func browser(url: String, role: String? = "AXTextArea", text: String? = "", pid: Int32 = 200,
                                label: String? = "auto") -> WindowContextSnapshot {
        var snapshot = WindowContextSnapshot()
        snapshot.bundleIdentifier = "com.google.Chrome"
        snapshot.processIdentifier = pid
        snapshot.windowTitle = "Chat - Google Chrome"
        snapshot.documentURL = url
        snapshot.focusedRole = role
        snapshot.focusedText = text
        snapshot.focusedLabel = label == "auto"
            ? (url.contains("claude.ai") ? "Write your prompt to Claude" : "Ask ChatGPT")
            : label
        return snapshot
    }

    private static func desktopApp(role: String? = "AXTextArea", text: String? = "") -> WindowContextSnapshot {
        var snapshot = WindowContextSnapshot()
        snapshot.bundleIdentifier = "com.openai.chat"
        snapshot.processIdentifier = 300
        snapshot.focusedRole = role
        snapshot.focusedText = text
        return snapshot
    }

    private static func target(_ start: WindowContextSnapshot?, _ atPaste: WindowContextSnapshot?) -> PromptOriginFlag.Target? {
        PromptOriginFlag.target(start: start, atPaste: atPaste, homeDirectory: home)
    }

    private static func terminalTarget(title: String = "✳ Fix the tests", textBeforeCaret: String? = nil) -> PromptOriginFlag.Target {
        target(terminal(title: title), terminal(title: title, textBeforeCaret: textBeforeCaret))!
    }

    // MARK: Which pastes are marked

    private static func testEachVendorGetsItsOwnFlag() {
        // The names each vendor's own client uses to record that a prompt
        // was spoken rather than typed.
        expectEqual(PromptOriginFlag.marker(for: .claude), claudeMarker)
        expectEqual(PromptOriginFlag.marker(for: .openAI), openAIMarker)
    }

    private static func testOnlyCleanedDictationIsMarked() {
        expectEqual(PromptOriginFlag.applies(to: .cleanedDictation, enabled: true), true)
        // Exact mode promises the words as spoken; commands, edits,
        // transforms and macros are not the user's prompt text.
        expectEqual(PromptOriginFlag.applies(to: .exactWording, enabled: true), false)
        expectEqual(PromptOriginFlag.applies(to: .other, enabled: true), false)
        expectEqual(PromptOriginFlag.applies(to: .cleanedDictation, enabled: false), false)
    }

    private static func testTargetNeedsAPromptSurfaceAtPasteTime() {
        let claude = target(terminal(), terminal())
        expectEqual(claude?.vendor, .claude)
        let chatGPT = target(browser(url: "https://chatgpt.com/c/abc"), browser(url: "https://chatgpt.com/c/abc"))
        expectEqual(chatGPT?.vendor, .openAI)
        // The page URL changes when a new chat gets its id; still the same prompt surface.
        expectEqual(target(browser(url: "https://claude.ai/new"), browser(url: "https://claude.ai/chat/abc"))?.vendor, .claude)
        // No reading at paste time, or none at the start: no flag.
        expectEqual(target(terminal(), nil), nil)
        expectEqual(target(nil, terminal()), nil)
        // A shell, or a session next to a shell in another tab: not certain.
        expectEqual(target(terminal(jobs: [["zsh"]]), terminal(jobs: [["zsh"]])), nil)
        expectEqual(target(terminal(), terminal(jobs: [["claude"], ["zsh"]])), nil)
    }

    private static func testSwitchingAwayBeforeThePasteMeansNoFlag() {
        // Recording started in the agent's terminal; by the time of the
        // paste the user is somewhere else. The paste goes there, so the
        // flag must not.
        var chat = WindowContextSnapshot()
        chat.bundleIdentifier = "com.tinyspeck.slackmacgap"
        chat.processIdentifier = 400
        chat.focusedRole = "AXTextArea"
        chat.focusedText = ""
        expectEqual(target(terminal(), chat), nil)
        // Another browser tab.
        expectEqual(target(browser(url: "https://claude.ai/new"), browser(url: "https://example.com/doc")), nil)
        // A terminal tab that now runs a shell.
        expectEqual(target(terminal(), terminal(jobs: [["zsh"]])), nil)
        // Started elsewhere, ended in a prompt box: the dictation was not
        // begun as a prompt, so stay out of it.
        expectEqual(target(chat, terminal()), nil)
        // A different vendor's prompt, or another app of the same vendor.
        expectEqual(target(browser(url: "https://claude.ai/new"), browser(url: "https://chatgpt.com/")), nil)
        expectEqual(target(terminal(), terminal(pid: 101)), nil)
    }

    private static func testWebAndAppNeedThePromptBoxFocused() {
        let page = "https://claude.ai/chat/abc"
        expectEqual(target(browser(url: page), browser(url: page, role: "AXTextArea"))?.vendor, .claude)
        // The address bar, the find bar, a search or rename field.
        expectEqual(target(browser(url: page), browser(url: page, role: "AXTextField")), nil)
        // Focus could not be read: not certain.
        expectEqual(target(browser(url: page), browser(url: page, role: nil)), nil)
        expectEqual(target(desktopApp(), desktopApp(role: "AXTextArea"))?.vendor, .openAI)
        expectEqual(target(desktopApp(), desktopApp(role: "AXTextField")), nil)
        expectEqual(target(desktopApp(), desktopApp(role: nil)), nil)
        // On a chat page the box must also be the one the site labels as
        // its prompt: a document or code editor beside the chat is a
        // multi-line text box too.
        expectEqual(target(browser(url: page), browser(url: page, label: "Document editor")), nil)
        expectEqual(target(browser(url: page), browser(url: page, label: nil)), nil)
        expectEqual(target(browser(url: page), browser(url: page, label: "write your prompt to claude "))?.vendor, .claude)
        // Other boxes name the product too; only the prompt box's own
        // label counts. A reworded or translated page goes without a flag.
        expectEqual(target(browser(url: page), browser(url: page, label: "Tell Claude what went wrong")), nil)
        expectEqual(target(browser(url: page), browser(url: page, label: "Répondre à Claude")), nil)
        let chat = "https://chatgpt.com/c/abc"
        expectEqual(target(browser(url: chat), browser(url: chat, label: "Canvas"))?.vendor, nil)
        expectEqual(target(browser(url: chat), browser(url: chat, label: "What traits should ChatGPT have?")), nil)
        // One site's label on the other's page proves nothing.
        expectEqual(target(browser(url: chat), browser(url: chat, label: "Write your prompt to Claude")), nil)
        expectEqual(target(browser(url: chat), browser(url: chat, label: "Ask ChatGPT"))?.vendor, .openAI)
        // A box whose text could not be read cannot say whether the prompt
        // is already flagged: leave it alone.
        expectEqual(target(browser(url: page), browser(url: page, text: nil)), nil)
        expectEqual(target(desktopApp(), desktopApp(text: nil)), nil)
    }

    private static func testTerminalNeedsNoFocusedField() {
        // A terminal has no prompt box to focus; the foreground job decides.
        let found = target(terminal(), terminal())
        expectEqual(found?.vendor, .claude)
        expectEqual(found?.fieldText, nil)
        // Not every terminal reports what has focus.
        expectEqual(target(terminal(), terminal(role: nil))?.vendor, .claude)
        // But the terminal app's own one-line fields — find bar, tab or
        // window rename, a settings field — are not the agent's prompt.
        expectEqual(target(terminal(), terminal(role: "AXTextField")), nil)
        expectEqual(target(terminal(), terminal(role: "AXComboBox")), nil)
        expectEqual(target(terminal(), terminal(role: "AXSearchField")), nil)
    }

    private static func testShellAndMemoryLinesAreNotPrompts() {
        // Agents run a line starting with "!" as a shell command and file
        // one starting with "#" as a note. When the terminal shows the
        // line being typed, those never get the flag.
        func atLine(_ text: String?) -> PromptOriginFlag.Target? {
            target(terminal(), terminal(textBeforeCaret: text))
        }
        expectEqual(atLine("earlier output\n! git sta")?.vendor, nil)
        expectEqual(atLine("earlier output\n│ ! git sta")?.vendor, nil)
        expectEqual(atLine("earlier output\n› !ls")?.vendor, nil)
        expectEqual(atLine("> # remember to run the linter")?.vendor, nil)
        // An ordinary prompt line, an empty one, and a screen that cannot be read.
        expectEqual(atLine("earlier output\n> fix the tests and ")?.vendor, .claude)
        expectEqual(atLine("! ran earlier\n> ")?.vendor, .claude)
        expectEqual(atLine(nil)?.vendor, .claude)
    }

    // MARK: Once per prompt

    private static func testFlagIsAppendedOncePerPrompt() {
        var flags = PromptOriginFlag()
        let first = flags.text(for: "Fix the failing test.", target: terminalTarget(), now: start)
        expectEqual(first, "Fix the failing test. " + claudeMarker)
        // A second chunk dictated into the same prompt a few seconds later.
        let second = flags.text(for: "Then run the linter.", target: terminalTarget(), now: start.addingTimeInterval(20))
        expectEqual(second, "Then run the linter.")
    }

    private static func testTheWholeFieldSaysWhetherThePromptIsFlagged() {
        let page = "https://chatgpt.com/c/abc"
        var flags = PromptOriginFlag()
        // The flag sits far above the caret, behind several long chunks.
        let longPrompt = "Ship it. " + openAIMarker + " " + String(repeating: "and then some more detail ", count: 40)
        let flagged = target(browser(url: page), browser(url: page, text: longPrompt))!
        expectEqual(flags.text(for: "And update the docs.", target: flagged, now: start), "And update the docs.")
        // A readable field without the flag is a new prompt whatever the clock says.
        let typed = target(browser(url: page), browser(url: page, text: "Typed by hand so far. "))!
        expectEqual(flags.text(for: "Two.", target: typed, now: start.addingTimeInterval(5)), "Two. " + openAIMarker)
    }

    private static func testAnEmptyFieldIsANewPrompt() {
        let page = "https://claude.ai/new"
        var flags = PromptOriginFlag()
        let empty = target(browser(url: page), browser(url: page, text: ""))!
        expectEqual(flags.text(for: "One.", target: empty, now: start), "One. " + claudeMarker)
        // Sent by hand, box empty again a few seconds later.
        expectEqual(flags.text(for: "Two.", target: empty, now: start.addingTimeInterval(8)), "Two. " + claudeMarker)
    }

    private static func testTerminalTextCanOnlySayAlreadyFlagged() {
        var flags = PromptOriginFlag()
        // A long pause, but the flag is still visible just before the cursor.
        _ = flags.text(for: "One.", target: terminalTarget(), now: start)
        let visible = terminalTarget(textBeforeCaret: "> One. " + claudeMarker + " ")
        let later = start.addingTimeInterval(PromptOriginFlag.promptIdleInterval + 30)
        expectEqual(flags.text(for: "Two.", target: visible, now: later), "Two.")
        // Not seeing it proves nothing: the screen shows only the last few
        // lines, so the clock still decides.
        let hidden = terminalTarget(textBeforeCaret: "> a long prompt that scrolled ")
        expectEqual(flags.text(for: "Three.", target: hidden, now: later.addingTimeInterval(10)), "Three.")
    }

    private static func testANewPromptAfterAPauseIsFlaggedAgain() {
        var flags = PromptOriginFlag()
        _ = flags.text(for: "One.", target: terminalTarget(), now: start)
        // Chunks keep the prompt "open"; the pause is measured from the last one.
        _ = flags.text(for: "Two.", target: terminalTarget(), now: start.addingTimeInterval(50))
        let stillOpen = flags.text(for: "Three.", target: terminalTarget(), now: start.addingTimeInterval(100))
        expectEqual(stillOpen, "Three.")
        let later = flags.text(for: "Four.", target: terminalTarget(),
                               now: start.addingTimeInterval(100 + PromptOriginFlag.promptIdleInterval + 1))
        expectEqual(later, "Four. " + claudeMarker)
    }

    private static func testSubmittingStartsANewPrompt() {
        var flags = PromptOriginFlag()
        _ = flags.text(for: "One.", target: terminalTarget(), now: start)
        flags.promptWasSubmitted(to: terminalTarget().destination)
        let next = flags.text(for: "Two.", target: terminalTarget(), now: start.addingTimeInterval(3))
        expectEqual(next, "Two. " + claudeMarker)
    }

    private static func testATerminalTitleDoesNotStartANewPrompt() {
        // Agents animate a glyph in the title while working, wherever the
        // terminal puts it, and titles carry sizes and paths that change.
        // None of that is a new prompt, so the title is not part of the key.
        var flags = PromptOriginFlag()
        _ = flags.text(for: "One.", target: terminalTarget(title: "✳ Fix the tests"), now: start)
        let spinning = flags.text(for: "Two.", target: terminalTarget(title: "sam — ⠐ Fix the tests — 120×40"),
                                  now: start.addingTimeInterval(8))
        expectEqual(spinning, "Two.")
        let resized = flags.text(for: "Three.", target: terminalTarget(title: "sam — ⠂ Fix the tests — 100×40"),
                                 now: start.addingTimeInterval(16))
        expectEqual(resized, "Three.")
    }

    private static func testDifferentAppsAreIndependent() {
        var flags = PromptOriginFlag()
        _ = flags.text(for: "One.", target: terminalTarget(), now: start)
        let page = "https://claude.ai/new"
        let web = target(browser(url: page), browser(url: page))!
        expectEqual(flags.text(for: "Two.", target: web, now: start.addingTimeInterval(3)), "Two. " + claudeMarker)
    }

    private static func testWhatIsPastedWhenTheMomentComes() {
        let flagged = "Ship it. " + claudeMarker
        func pasted(flaggedFor: Int32?, frontmost: Int32?, replacementSelected: Bool? = nil) -> String {
            PromptOriginFlag.textToPaste(flagged: flagged, spoken: "Ship it.", flaggedFor: flaggedFor,
                                         frontmost: frontmost, replacementSelected: replacementSelected)
        }
        // The prompt box's app is still in front.
        expectEqual(pasted(flaggedFor: 100, frontmost: 100), flagged)
        // Another app came to the front before the paste, or none is known.
        expectEqual(pasted(flaggedFor: 100, frontmost: 200), "Ship it.")
        expectEqual(pasted(flaggedFor: 100, frontmost: nil), "Ship it.")
        // Text replacing an earlier flagged paste keeps the flag only when
        // that paste was found and selected; otherwise it lands as new
        // text, somewhere unchecked.
        expectEqual(pasted(flaggedFor: nil, frontmost: 200, replacementSelected: true), flagged)
        expectEqual(pasted(flaggedFor: nil, frontmost: 200, replacementSelected: false), "Ship it.")
        // Flagged for nobody and replacing nothing: nothing vouches for it.
        expectEqual(pasted(flaggedFor: nil, frontmost: 100), "Ship it.")
    }

    private static func testNothingIsAddedToEmptyText() {
        var flags = PromptOriginFlag()
        expectEqual(flags.text(for: "  ", target: terminalTarget(), now: start), "  ")
        // And it does not count as the prompt's first dictation.
        expectEqual(flags.text(for: "One.", target: terminalTarget(), now: start.addingTimeInterval(2)), "One. " + claudeMarker)
    }

    // MARK: Text helpers

    private static func testFlaggedTextIsRecognised() {
        // Text ending in a flag needs a space after it before the next
        // dictation, just as text ending in a full stop does.
        expectEqual(PromptOriginFlag.endsWithMarker("Ship it. " + claudeMarker), true)
        expectEqual(PromptOriginFlag.endsWithMarker("Ship it. " + openAIMarker), true)
        expectEqual(PromptOriginFlag.endsWithMarker("Ship it."), false)
        expectEqual(PromptOriginFlag.endsWithMarker(#"the config is {"debug":true}"#), false)
    }

    private static func testMarkersAreRemovedFromText() {
        // What sits before the caret is shown to the cleanup model and
        // reused by follow-up commands; the flag is not something the user
        // wrote, so it is taken out first.
        expectEqual(PromptOriginFlag.removingMarkers(from: "Fix the failing test. " + claudeMarker + " "), "Fix the failing test. ")
        expectEqual(PromptOriginFlag.removingMarkers(from: "Ship it. " + openAIMarker), "Ship it.")
        expectEqual(PromptOriginFlag.removingMarkers(from: "One. " + claudeMarker + " Two."), "One. Two.")
        expectEqual(PromptOriginFlag.removingMarkers(from: "Nothing to remove."), "Nothing to remove.")
        expectEqual(PromptOriginFlag.removingMarkers(from: #"keep {"debug":true} as typed"#), #"keep {"debug":true} as typed"#)
    }

    private static func testReplacementKeepsTheFlag() {
        // "Make that shorter" or a revert replaces the earlier paste, flag
        // and all; the prompt is still a spoken one.
        expectEqual(PromptOriginFlag.keepingMarker(of: "Fix the failing test. " + claudeMarker, on: "Fix the test."),
                    "Fix the test. " + claudeMarker)
        expectEqual(PromptOriginFlag.keepingMarker(of: "Ship it. " + openAIMarker, on: "Ship."), "Ship. " + openAIMarker)
        expectEqual(PromptOriginFlag.keepingMarker(of: "No flag here.", on: "Shorter."), "Shorter.")
        // A flag in the middle belongs to an earlier chunk that stays put.
        expectEqual(PromptOriginFlag.keepingMarker(of: "One. " + claudeMarker + " Two.", on: "Dos."), "Dos.")
        // Nothing replaces it: nothing to flag.
        expectEqual(PromptOriginFlag.keepingMarker(of: "One. " + claudeMarker, on: ""), "")
    }

    private static func testSettingDefaultsOn() {
        let suite = "megaphone.tests.promptflag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        expectEqual(PromptOriginFlag.isEnabled(in: defaults), true)
        defaults.set(false, forKey: PromptOriginFlag.storageKey)
        expectEqual(PromptOriginFlag.isEnabled(in: defaults), false)
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected {
            print("PromptOriginFlagTests failure at line \(line): expected \(expected), got \(actual)")
            exit(1)
        }
    }
}
