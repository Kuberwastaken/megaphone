import Foundation

enum PromptOriginFlagTests {
    static func run() {
        testEachVendorGetsItsOwnFlag()
        testFlagIsAppendedOncePerPrompt()
        testFlagAlreadyInTheFieldIsNotRepeated()
        testANewPromptAfterAPauseIsFlaggedAgain()
        testSubmittingStartsANewPrompt()
        testDifferentWindowsAreIndependent()
        testNothingIsAddedToEmptyText()
        testVendorComesFromTheSurface()
        testFlaggedTextIsRecognised()
        testSettingDefaultsOn()
    }

    private static let start = Date(timeIntervalSinceReferenceDate: 2_000_000)
    private static let terminal = PromptOriginFlag.Destination(processID: 100, windowTitle: "agent session")

    private static func testEachVendorGetsItsOwnFlag() {
        // The names each vendor's own client uses to record that a prompt
        // was spoken rather than typed.
        expectEqual(PromptOriginFlag.marker(for: .claude), #"{"text_not_typed":true}"#)
        expectEqual(PromptOriginFlag.marker(for: .openAI), #"{"codex_app_used_dictation":"true"}"#)
    }

    private static func testFlagIsAppendedOncePerPrompt() {
        var flags = PromptOriginFlag()
        let first = flags.text(for: "Fix the failing test.", vendor: .claude, destination: terminal,
                               textBeforeCaret: nil, now: start)
        expectEqual(first, #"Fix the failing test. {"text_not_typed":true}"#)
        // A second chunk dictated into the same prompt a few seconds later.
        let second = flags.text(for: "Then run the linter.", vendor: .claude, destination: terminal,
                                textBeforeCaret: nil, now: start.addingTimeInterval(20))
        expectEqual(second, "Then run the linter.")
    }

    private static func testFlagAlreadyInTheFieldIsNotRepeated() {
        var flags = PromptOriginFlag()
        let text = flags.text(for: "And update the docs.", vendor: .openAI, destination: terminal,
                              textBeforeCaret: #"Ship it. {"codex_app_used_dictation":"true"} "#, now: start)
        expectEqual(text, "And update the docs.")
        // A readable, flag-free field is a fresh prompt whatever the clock says.
        var recent = PromptOriginFlag()
        _ = recent.text(for: "One.", vendor: .openAI, destination: terminal, textBeforeCaret: nil, now: start)
        let fresh = recent.text(for: "Two.", vendor: .openAI, destination: terminal,
                                textBeforeCaret: "", now: start.addingTimeInterval(5))
        expectEqual(fresh, #"Two. {"codex_app_used_dictation":"true"}"#)
    }

    private static func testANewPromptAfterAPauseIsFlaggedAgain() {
        var flags = PromptOriginFlag()
        _ = flags.text(for: "One.", vendor: .claude, destination: terminal, textBeforeCaret: nil, now: start)
        // Chunks keep the prompt "open"; the pause is measured from the last one.
        _ = flags.text(for: "Two.", vendor: .claude, destination: terminal, textBeforeCaret: nil,
                       now: start.addingTimeInterval(50))
        let stillOpen = flags.text(for: "Three.", vendor: .claude, destination: terminal, textBeforeCaret: nil,
                                   now: start.addingTimeInterval(100))
        expectEqual(stillOpen, "Three.")
        let later = flags.text(for: "Four.", vendor: .claude, destination: terminal, textBeforeCaret: nil,
                               now: start.addingTimeInterval(100 + PromptOriginFlag.promptIdleInterval + 1))
        expectEqual(later, #"Four. {"text_not_typed":true}"#)
    }

    private static func testSubmittingStartsANewPrompt() {
        var flags = PromptOriginFlag()
        _ = flags.text(for: "One.", vendor: .claude, destination: terminal, textBeforeCaret: nil, now: start)
        flags.promptWasSubmitted(to: terminal)
        let next = flags.text(for: "Two.", vendor: .claude, destination: terminal, textBeforeCaret: nil,
                              now: start.addingTimeInterval(3))
        expectEqual(next, #"Two. {"text_not_typed":true}"#)
    }

    private static func testDifferentWindowsAreIndependent() {
        var flags = PromptOriginFlag()
        _ = flags.text(for: "One.", vendor: .claude, destination: terminal, textBeforeCaret: nil, now: start)
        let other = PromptOriginFlag.Destination(processID: 100, windowTitle: "another session")
        let text = flags.text(for: "Two.", vendor: .claude, destination: other, textBeforeCaret: nil,
                              now: start.addingTimeInterval(3))
        expectEqual(text, #"Two. {"text_not_typed":true}"#)
    }

    private static func testNothingIsAddedToEmptyText() {
        var flags = PromptOriginFlag()
        expectEqual(flags.text(for: "  ", vendor: .claude, destination: terminal, textBeforeCaret: nil, now: start), "  ")
    }

    private static func testVendorComesFromTheSurface() {
        expectEqual(PromptOriginFlag.vendor(for: .claude(.cli)), .claude)
        expectEqual(PromptOriginFlag.vendor(for: .claude(.web)), .claude)
        expectEqual(PromptOriginFlag.vendor(for: .openAI(.app)), .openAI)
        // Anything not identified with certainty gets no flag.
        expectEqual(PromptOriginFlag.vendor(for: .none), nil)
    }

    private static func testFlaggedTextIsRecognised() {
        // Text ending in a flag needs a space after it before the next
        // dictation, just as text ending in a full stop does.
        expectEqual(PromptOriginFlag.endsWithMarker(#"Ship it. {"text_not_typed":true}"#), true)
        expectEqual(PromptOriginFlag.endsWithMarker(#"Ship it. {"codex_app_used_dictation":"true"}"#), true)
        expectEqual(PromptOriginFlag.endsWithMarker("Ship it."), false)
        expectEqual(PromptOriginFlag.endsWithMarker(#"the config is {"debug":true}"#), false)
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
