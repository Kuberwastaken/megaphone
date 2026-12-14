import Foundation

enum SmartCleanupValidationTests {
    static func run() {
        testSpokenProfanitySurvives()
        testTruncatedTranscriptIsRejected()
        testOrdinaryCleanupIsAccepted()
        testListFormattingIsAllowed()
        testBlockMarkdownIsRejected()
        testSelectionTransformsAreUnaffected()
        testAssistantOpeningsThatWereDictated()
        testPartlyDroppedLongDictationIsRejected()
    }

    /// People dictate sentences that start like an assistant reply; those
    /// were downgraded to Basic as "the model replied instead of transcribing".
    private static func testAssistantOpeningsThatWereDictated() {
        expectAccepted("Here's the plan for tomorrow.", source: "here's the plan for tomorrow")
        expectAccepted("Here\u{2019}s the plan for tomorrow.", source: "Here's the plan for tomorrow")
        expectAccepted("Here is the plan for tomorrow.", source: "here's the plan for tomorrow")
        expectAccepted("I can't make it on Friday.", source: "I cannot make it on Friday")
        expectAccepted("I'm sorry I missed your call.", source: "I'm sorry I missed your call")
        expectAccepted("Sure, I'll send it over.", source: "sure I'll send it over")
        expectAccepted("Certainly not before lunch.", source: "Certainly, not before lunch.")

        // Still suspicious when the speaker did not open that way.
        expectRejected("Here's the cleaned-up text: ship it today.", source: "ship it today")
        expectRejected("Here\u{2019}s the cleaned-up text: ship it today.", source: "ship it today")
        expectRejected("I'm sorry, but I can't help with that.", source: "tell them the deal is off")
        expectRejected("Sure, ship it today.", source: "ship it today")
        // The source must open with the phrase, not merely contain it.
        expectRejected("I can't do that.", source: "tell them I can't do that")
    }

    /// The on-device model sometimes truncates at, or paraphrases around, profanity even
    /// though the system prompt asks it to preserve it. Falling back to basic cleanup keeps
    /// the speaker's words instead of silently censoring them.
    /// On a long passage the small model sometimes returns only part of it.
    /// Losing 40% used to pass, because only a loss of more than half was caught.
    private static func testPartlyDroppedLongDictationIsRejected() {
        let sentences = [
            "First we should move the import job to the nightly window so it stops colliding with the report run.",
            "Second the retry logic needs a ceiling because right now a failing partner endpoint is retried forever.",
            "Third I want the dashboard to show queue depth per tenant instead of one global number.",
            "After that we can look at the alert thresholds since most of the pages last week were noise.",
            "Finally please write down the rollback steps before anyone touches the migration script again.",
        ]
        let source = sentences.joined(separator: " ")
        // The first three sentences, cleanly written: plausible, and 40% short.
        expectRejected(sentences.prefix(3).joined(separator: " "), source: source)
        // A summary keeps the gist and loses the words.
        expectRejected("Move the import job, cap retries, show per-tenant queue depth, review alerts and document rollback.",
                       source: source)
        // Real cleanup of the same passage keeps nearly every word.
        let cleaned = source
            .replacingOccurrences(of: "First we", with: "First, we")
            .replacingOccurrences(of: "Second the", with: "Second, the")
            .replacingOccurrences(of: "Finally please", with: "Finally, please")
        expectAccepted(cleaned, source: source)
        // A list made from it keeps the words too.
        expectAccepted(sentences.map { "- " + $0 }.joined(separator: "\n"), source: source)
        // A resolved self-correction in a long passage loses only a few words.
        let corrected = source + " Let us meet on Thursday no actually on Wednesday after lunch to go through it."
        expectAccepted(source + " Let us meet on Wednesday after lunch to go through it.", source: corrected)
        // Short dictations keep the old, looser rule: "um yeah so ship it" -> "Ship it."
        expectAccepted("Ship it.", source: "yeah so ship it")
    }

    private static func testSpokenProfanitySurvives() {
        expectRejected("What", source: "What the fuck?")
        expectRejected("I think we should ship this.", source: "What the fuck?")
        expectRejected("This is nonsense and I'm annoyed.", source: "This is bullshit and I'm pissed")

        expectAccepted("What the fuck?", source: "What the fuck?")
        expectAccepted("What the fuck, man.", source: "what the fuck man")
        expectAccepted("This is bullshit and I'm pissed.", source: "this is bullshit and I'm pissed")
    }

    private static func testTruncatedTranscriptIsRejected() {
        expectRejected(
            "Let's ship.",
            source: "Let's ship the release on Wednesday once the build finishes and QA signs off."
        )
    }

    private static func testOrdinaryCleanupIsAccepted() {
        expectAccepted("I think we should ship it.", source: "um so I think we should uh ship it you know")
        expectAccepted(
            "Let's meet Wednesday after lunch.",
            source: "let's meet Thursday no actually Wednesday after lunch"
        )
        expectAccepted("Is this working properly now?", source: "Is this working properly now?")
    }

    private static func testListFormattingIsAllowed() {
        expectAccepted("- option one\n- option two", source: "Give me the two options.")
        expectAccepted("1. First\n2. Second", source: "What are the steps?")
    }

    /// Bullets are fine, but fencing or heading plain dictated prose never is.
    private static func testBlockMarkdownIsRejected() {
        expectRejected("```\nShip the build.\n```", source: "Ship the build.")
        expectRejected("# Ship the build.", source: "Ship the build.")
        expectRejected("> Ship the build.", source: "Ship the build.")

        expectAccepted(
            "```\nwrap the next line in a code block\n```",
            source: "wrap the next line in a code block"
        )
    }

    /// Selection rewrites legitimately shorten, expand, or reword text on request.
    private static func testSelectionTransformsAreUnaffected() {
        expectAccepted("Short.", source: "A much longer sentence that the user asked to shorten.", allowsExpansion: true)
        expectAccepted("Please review this.", source: "review this damn thing", allowsExpansion: true)
    }

    private static func expectRejected(
        _ output: String,
        source: String,
        allowsExpansion: Bool = false,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        expect(
            !accepts(output, source: source, allowsExpansion: allowsExpansion),
            "Expected \(output.debugDescription) to be rejected for source \(source.debugDescription)",
            file: file,
            line: line
        )
    }

    private static func expectAccepted(
        _ output: String,
        source: String,
        allowsExpansion: Bool = false,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        expect(
            accepts(output, source: source, allowsExpansion: allowsExpansion),
            "Expected \(output.debugDescription) to be accepted for source \(source.debugDescription)",
            file: file,
            line: line
        )
    }

    private static func accepts(_ output: String, source: String, allowsExpansion: Bool) -> Bool {
        do {
            try AppleFoundationModelsPostProcessor.validate(
                output,
                source: source,
                allowsExpansion: allowsExpansion
            )
            return true
        } catch {
            return false
        }
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !condition {
            fatalError("\(file):\(line): \(message)")
        }
    }
}
