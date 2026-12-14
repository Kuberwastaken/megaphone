import Foundation

enum DictationCleanupSettingsTests {
    static func run() {
        testSettingsAreParsedOnce()
        testRequestCarriesContextAndPreferences()
        testRequestCanContinueEarlierText()
        testEnforcementAppliesCorrectionsOnceAndRestrainsPunctuation()
        testTheDeterministicStepsMatchTheTidier()
        testStreamedAssemblyEnforcesOnlyModelCleanedParts()
    }

    private static func testStreamedAssemblyEnforcesOnlyModelCleanedParts() {
        // A swap pair changes text every time it is applied, so applying the
        // corrections twice to a part is visible.
        let parsed = settings(style: .noEllipses, corrections: "left -> right\nright -> left")
        let raw = "Turn left at the gate..."
        let basic = parsed.tidied(parsed.restrainingPausePunctuation(raw))
        expectEqual(basic, "Turn right at the gate.", "the basic text already has the corrections")
        var enforced: [String] = []
        let assembled = StreamedCleanupAssembly.assemble(
            [(text: basic, cleanedByModel: false), (text: "Then keep left... Past the barn.", cleanedByModel: true)],
            enforcing: { text in
                enforced.append(text)
                return parsed.enforcingPreferences(on: text)
            }
        )
        expectEqual(enforced, ["Then keep left... Past the barn."], "only the model's part is enforced, once")
        expectEqual(assembled, "Turn right at the gate. Then keep right Past the barn.",
                    "the basic part is left alone and the model's part gets its corrections and punctuation")
    }

    private static func settings(
        style: TranscriptTidier.PunctuationStyle = .standard,
        corrections: String = "",
        formality: WritingFormality = .balanced
    ) -> DictationCleanupSettings {
        DictationCleanupSettings(
            customVocabulary: "Acme Cloud, Zentrix\nkubectl, ",
            wordCorrections: corrections,
            customSystemPrompt: "  ",
            customContextPrompt: "Prefer British spelling.",
            outputLanguage: "",
            punctuationStyle: style,
            formality: formality
        )
    }

    private static let context = AppContext(
        appName: "Notes",
        bundleIdentifier: "com.apple.Notes",
        windowTitle: "Weekly plan",
        selectedText: "selected words",
        textBeforeCaret: "Earlier text.",
        currentActivity: "Editing a note."
    )

    private static func testSettingsAreParsedOnce() {
        let parsed = settings(corrections: "acme -> Acme Cloud\nzen tricks => Zentrix")
        expectEqual(parsed.vocabulary, ["Acme Cloud", "Zentrix", "kubectl"], "vocabulary split on commas and lines")
        expectEqual(parsed.corrections.map(\.replacement), ["Acme Cloud", "Zentrix"], "corrections parsed")
        expectEqual(parsed.customInstructions, "Prefer British spelling.", "blank prompts are dropped")
    }

    private static func testRequestCarriesContextAndPreferences() {
        let parsed = settings(style: .minimal, corrections: "acme -> Acme Cloud", formality: .formal)
        let request = parsed.request(for: "the input text", context: context, textBeforeCaret: context.textBeforeCaret)
        expectEqual(request.transcript, "the input text", "transcript")
        expectEqual(request.appName, "Notes", "app name")
        expectEqual(request.bundleIdentifier, "com.apple.Notes", "bundle identifier")
        expectEqual(request.windowTitle, "Weekly plan", "window title")
        expectEqual(request.selectedText, "selected words", "selected text")
        expectEqual(request.textBeforeCaret, "Earlier text.", "text before caret")
        expectEqual(request.contextSummary, "Editing a note.", "context summary")
        expectEqual(request.vocabulary, ["Acme Cloud", "Zentrix", "kubectl"], "vocabulary")
        expectEqual(request.corrections.map(\.heard), ["acme"], "correction heard")
        expectEqual(request.corrections.map(\.written), ["Acme Cloud"], "correction written")
        expectEqual(request.customInstructions, "Prefer British spelling.", "custom instructions")
        expect(request.formality == .formal, "formality")
        expect(request.punctuationStyle == .minimal, "punctuation style")
    }

    private static func testRequestCanContinueEarlierText() {
        // A part cleaned after another continues that part's cleaned text,
        // not whatever stood before the caret when recording started.
        let request = settings().request(for: "next part", context: context, textBeforeCaret: "The first part.")
        expectEqual(request.textBeforeCaret, "The first part.", "text before caret is the given continuation")
    }

    private static func testEnforcementAppliesCorrectionsOnceAndRestrainsPunctuation() {
        let parsed = settings(style: .noEllipses, corrections: "acme -> Acme Cloud")
        expectEqual(parsed.enforcingPreferences(on: "We use acme... And it works."), "We use Acme Cloud And it works.",
                    "corrections applied and ellipses removed without recasing")
        expectEqual(parsed.enforcingPreferences(on: "We use Acme Cloud today."), "We use Acme Cloud today.",
                    "a correction already applied is not applied again")
    }

    private static func testTheDeterministicStepsMatchTheTidier() {
        let parsed = settings(style: .minimal, corrections: "acme -> Acme Cloud")
        let raw = "So um, we moved the meeting. To Thursday, uh, with acme."
        let expectedRestrained = TranscriptTidier.restrainPunctuation(raw, style: .minimal, protectedTerms: parsed.vocabulary)
        expectEqual(parsed.restrainingPausePunctuation(raw), expectedRestrained, "restraint is the tidier's")
        expectEqual(parsed.tidied(expectedRestrained),
                    TranscriptTidier.smartCleanupInput(expectedRestrained, corrections: parsed.corrections),
                    "tidying is the tidier's")
    }

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition {
            print("DictationCleanupSettingsTests failure at line \(line): \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: UInt = #line) {
        if actual != expected {
            print("DictationCleanupSettingsTests failure at line \(line): \(message)\n  expected: \(expected)\n  actual:   \(actual)")
            exit(1)
        }
    }
}
