import Foundation

/// A part of a dictation cleaned after another continues that part's cleaned
/// text. The speaker may well repeat its last words ("…not what I meant.
/// What I meant is…"), so unlike text that stood before the caret it must
/// never be stripped from the output.
enum PrecedingDictationTests {
    static func run() {
        testARepeatedOpeningAfterThePreviousPartIsKept()
        testARepeatedOpeningAfterTheCaretIsStillStripped()
        testCasingFollowsThePreviousPart()
        testThePromptHintsAtThePreviousPartWithoutForbiddingRepetition()
        testSettingsCarryThePreviousPartSeparately()
    }

    private static func request(transcript: String, textBeforeCaret: String? = nil, precedingDictation: String? = nil) -> SmartCleanupRequest {
        SmartCleanupRequest(
            transcript: transcript,
            appName: "Notes",
            bundleIdentifier: "com.apple.Notes",
            windowTitle: nil,
            selectedText: nil,
            textBeforeCaret: textBeforeCaret,
            precedingDictation: precedingDictation,
            contextSummary: "",
            vocabulary: [],
            corrections: [],
            outputLanguage: "",
            customInstructions: ""
        )
    }

    private static func testARepeatedOpeningAfterThePreviousPartIsKept() {
        let cases = [
            ("We tried the staged plan last week, but that's not what I meant.",
             "What I meant is that the rollout should wait until Friday."),
            ("I restarted the build agent twice and it doesn't work.",
             "It doesn't work because the cache volume is full."),
        ]
        for (previous, part) in cases {
            // The model returned the part as it was: the real post-processing
            // must not cut its opening words.
            let output = try? AppleFoundationModelsPostProcessor.finishCleanup(
                part,
                for: request(transcript: part, precedingDictation: previous)
            )
            expectEqual(output, part, "a repeated opening after the previous part is kept")
        }
    }

    private static func testARepeatedOpeningAfterTheCaretIsStillStripped() {
        // Text already in the document before the caret is a different case:
        // the model sometimes glues it onto its output, so it is stripped.
        let output = try? AppleFoundationModelsPostProcessor.finishCleanup(
            "We agreed that the rollout should wait until Friday.",
            for: request(
                transcript: "should wait until Friday",
                textBeforeCaret: "We agreed that the rollout"
            )
        )
        expectEqual(output, "should wait until Friday.", "the caret text is still stripped")
    }

    private static func testCasingFollowsThePreviousPart() {
        let output = try? AppleFoundationModelsPostProcessor.finishCleanup(
            "the deploy failed overnight.",
            for: request(transcript: "the deploy failed overnight", precedingDictation: "Check the logs first.")
        )
        expectEqual(output, "The deploy failed overnight.", "after a finished sentence the part starts with a capital")
    }

    private static func testThePromptHintsAtThePreviousPartWithoutForbiddingRepetition() {
        let prompt = AppleFoundationModelsPostProcessor.cleanupPrompt(
            for: request(transcript: "What I meant is this.", precedingDictation: "That's not what I meant.")
        )
        expect(prompt.contains("That's not what I meant."), "the previous part is in the prompt")
        expect(!prompt.contains("never repeat it"), "the speaker may repeat it, so the prompt must not forbid that")
        expect(prompt.contains("capitalize its first word"), "the casing directive is given")
    }

    private static func testSettingsCarryThePreviousPartSeparately() {
        let settings = DictationCleanupSettings(
            customVocabulary: "", wordCorrections: "", customSystemPrompt: "", customContextPrompt: "",
            outputLanguage: "", punctuationStyle: .standard, formality: .balanced
        )
        let context = AppContext(appName: "Notes", bundleIdentifier: nil, windowTitle: nil, selectedText: nil,
                                 textBeforeCaret: "Caret text.", currentActivity: "")
        let part = settings.request(for: "next", context: context, textBeforeCaret: nil, precedingDictation: "Earlier part.")
        expectEqual(part.textBeforeCaret, nil, "a later part has no caret text to strip against")
        expectEqual(part.precedingDictation, "Earlier part.", "it carries the previous part instead")
    }

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition {
            print("PrecedingDictationTests failure at line \(line): \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: UInt = #line) {
        if actual != expected {
            print("PrecedingDictationTests failure at line \(line): \(message)\n  expected: \(String(reflecting: expected))\n  actual:   \(String(reflecting: actual))")
            exit(1)
        }
    }
}
