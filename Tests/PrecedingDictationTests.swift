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
        testAPartAfterAListOrColonStillBeginsASentence()
        testThePromptAlwaysSaysNewSentenceAfterThePreviousPart()
        testATranslatedPartIsAccepted()
    }

    /// With an Output Language set, each part comes back translated and
    /// shares almost no words with what was said; the word checks that
    /// catch dropped or invented text must not reject it.
    private static func testATranslatedPartIsAccepted() {
        let part = "We should write down the rollback steps before the next database upgrade, and make sure the support team knows who to call if the migration goes wrong overnight."
        let translated = "Nous devrions noter les étapes de retour arrière avant la prochaine mise à niveau de la base de données, et veiller à ce que l’équipe d’assistance sache qui appeler si la migration échoue pendant la nuit."
        let accepted = try? AppleFoundationModelsPostProcessor.finishCleanup(
            translated,
            for: request(transcript: part, precedingDictation: "Here is the plan for the weekend.", outputLanguage: "French")
        )
        expectEqual(accepted, translated, "a translated part is accepted")
        // Without an output language the same text is (rightly) rejected,
        // so the test above is really exercising the translating path.
        let rejected = try? AppleFoundationModelsPostProcessor.finishCleanup(
            translated,
            for: request(transcript: part, precedingDictation: "Here is the plan for the weekend.")
        )
        expectEqual(rejected, nil, "the same text without an output language is rejected")
    }

    /// The chunker only cuts at sentence ends, so a later part always begins
    /// a sentence — even when the previous part was cleaned into a list, or
    /// ends in a colon or without its final period.
    private static let previousPartsNotEndingInAPeriod = [
        "Here is what we need before we leave on Friday.\n\n- Oat milk\n- Coffee beans\n- Paper towels",
        "The steps for the release are:\n1. Freeze the branch\n2. Tag the build",
        "There are two things to sort out first:",
        "We spent the morning on the import job and it is finally running",
    ]

    private static func testAPartAfterAListOrColonStillBeginsASentence() {
        for previous in previousPartsNotEndingInAPeriod {
            let part = "It would also be good if it fits in one bag."
            let kept = try? AppleFoundationModelsPostProcessor.finishCleanup(
                part, for: request(transcript: part, precedingDictation: previous)
            )
            expectEqual(kept, part, "the capital the model kept stays after: \(previous.suffix(20).debugDescription)")
            let restored = try? AppleFoundationModelsPostProcessor.finishCleanup(
                "it would also be good if it fits in one bag.",
                for: request(transcript: "It would also be good if it fits in one bag", precedingDictation: previous)
            )
            expectEqual(restored, part, "a capital the model dropped is restored after: \(previous.suffix(20).debugDescription)")
        }
        // Real caret text that continues a sentence keeps its behaviour.
        let midSentence = try? AppleFoundationModelsPostProcessor.finishCleanup(
            "Definitely ship it.",
            for: request(transcript: "definitely ship it", textBeforeCaret: "I think we should")
        )
        expectEqual(midSentence, "definitely ship it.", "after caret text mid-sentence the first word is lowercased")
    }

    private static func testThePromptAlwaysSaysNewSentenceAfterThePreviousPart() {
        for previous in previousPartsNotEndingInAPeriod {
            let prompt = AppleFoundationModelsPostProcessor.cleanupPrompt(
                for: request(transcript: "It would also be good.", precedingDictation: previous)
            )
            expect(prompt.contains("capitalize its first word"), "new-sentence directive after: \(previous.suffix(20).debugDescription)")
            expect(!prompt.contains("start lowercase"), "never the mid-sentence directive after: \(previous.suffix(20).debugDescription)")
        }
    }

    private static func request(
        transcript: String,
        textBeforeCaret: String? = nil,
        precedingDictation: String? = nil,
        outputLanguage: String = ""
    ) -> SmartCleanupRequest {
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
            outputLanguage: outputLanguage,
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
