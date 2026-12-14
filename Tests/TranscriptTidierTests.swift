import Foundation

enum TranscriptTidierTests {
    static func run() {
        testFillers()
        testSafeRepeatedWordsAndStutters()
        testMeaningfulSpeechIsPreserved()
        testWhitespaceAndPunctuation()
        testCorrectionParsing()
        testCorrectionApplication()
        testReplacementTextIsNotProcessedAgain()
        testIdempotence()
        testEllipsesRemoved()
        testPauseCommasRemoved()
        testFalseSentenceBreaksJoined()
        testPunctuationKeptWhereMeaningful()
        testCorrectionsAreIdempotent()
        testCorrectionWhoseReplacementContainsTheHeardFormIsAppliedOnce()
        testSmartCleanupInputIsTidied()
    }

    /// Smart cleanup used to hand the model the untidied transcript and trust
    /// it to drop fillers; the small on-device model often kept them.
    private static func testSmartCleanupInputIsTidied() {
        expectEqual(
            TranscriptTidier.smartCleanupInput("I think uh we should   um ship it"),
            "I think we should ship it"
        )
        let mappings = TranscriptTidier.CorrectionMapping.parse("jason -> JSON")
        expectEqual(
            TranscriptTidier.smartCleanupInput("send the uh jason file", corrections: mappings),
            "send the JSON file"
        )
        // Nothing left after tidying: the model still gets what was said.
        expectEqual(TranscriptTidier.smartCleanupInput("  uh "), "uh")
    }

    // Inputs below are real SpeechAnalyzer output for speech with pauses.
    private static func restrain(_ text: String, _ style: TranscriptTidier.PunctuationStyle = .minimal, terms: [String] = []) -> String {
        TranscriptTidier.restrainPunctuation(text, style: style, protectedTerms: terms)
    }

    private static func testEllipsesRemoved() {
        expectEqual(
            restrain("Then I will... Head over to the office.", .noEllipses),
            "Then I will head over to the office."
        )
        expectEqual(restrain("And so...", .noEllipses), "And so.")
        expectEqual(restrain("Wait… what happened?", .noEllipses), "Wait what happened?")
        expectEqual(restrain("Well... I think so.", .noEllipses), "Well I think so.")
        expectEqual(restrain("Then... Head out", .standard), "Then... Head out")
    }

    private static func testPauseCommasRemoved() {
        expectEqual(
            restrain("So I was thinking, We should probably move the meeting."),
            "So I was thinking we should probably move the meeting."
        )
        expectEqual(
            restrain("The thing is, the client wants a new onboarding flow, with fewer steps."),
            "The thing is the client wants a new onboarding flow with fewer steps."
        )
        expectEqual(
            restrain("Maybe we could, try the Kubernetes deployment, Vercel style.", terms: ["Vercel"]),
            "Maybe we could try the Kubernetes deployment Vercel style."
        )
    }

    private static func testFalseSentenceBreaksJoined() {
        expectEqual(
            restrain("We should probably move the meeting. To Thursday afternoon, because the design review. Is not ready yet."),
            "We should probably move the meeting to Thursday afternoon because the design review is not ready yet."
        )
        expectEqual(restrain("It shipped. Then we celebrated."), "It shipped. Then we celebrated.")
        expectEqual(restrain("Use version 2. To start, run it."), "Use version 2. To start run it.")
        expectEqual(restrain("Let's talk. To be fair, it was late."), "Let's talk. To be fair it was late.")
        // Questions open with "Is", "Are", "Was", "Which": a real sentence, not a pause.
        expectEqual(restrain("We deployed it. Is it working?"), "We deployed it. Is it working?")
        expectEqual(restrain("Here are two options. Which one do you prefer?"), "Here are two options. Which one do you prefer?")
        // Everyday sentence openers stay sentences.
        expectEqual(restrain("Great work. By the way, the meeting moved."), "Great work. By the way the meeting moved.")
        expectEqual(restrain("Noted. From now on, use main."), "Noted. From now on use main.")
        expectEqual(restrain("Ship it. With that, we're done."), "Ship it. With that we're done.")
        expectEqual(restrain("I'll wait. Until then, nothing changes."), "I'll wait. Until then nothing changes.")
    }

    private static func testPunctuationKeptWhereMeaningful() {
        let unchanged = [
            "I need to buy apples, oranges, and pears.",
            "It costs 1,000 dollars.",
            "Hi Sam,\nThanks for the notes.",
            "Use 0...5 as the range.",
            "Spread ...args into the call.",
            "Well, I asked Sarah."
        ]
        expectEqual(restrain(unchanged[0]), unchanged[0])
        expectEqual(restrain(unchanged[1]), unchanged[1])
        expectEqual(restrain(unchanged[2]), unchanged[2])
        expectEqual(restrain(unchanged[3]), unchanged[3])
        expectEqual(restrain(unchanged[4]), unchanged[4])
        expectEqual(restrain(unchanged[5]), "Well I asked Sarah.")
        expectEqual(restrain("I told him, Sarah would call."), "I told him Sarah would call.")
        expectEqual(restrain("Okay, I'll do it."), "Okay I'll do it.")
        expectEqual(restrain("We deploy, NASA reviews."), "We deploy NASA reviews.")
        expectEqual(restrain("Open it, iPhone first."), "Open it iPhone first.")
    }

    private static func testCorrectionsAreIdempotent() {
        let mappings = TranscriptTidier.CorrectionMapping.parse("""
        next -> Next.js
        cuban eats -> Kubernetes
        versel -> Vercel
        """)
        let once = TranscriptTidier.apply(corrections: mappings, to: "Try the Cuban Eats deployment on Versel with next.")
        expectEqual(once, "Try the Kubernetes deployment on Vercel with Next.js.")
        expectEqual(TranscriptTidier.apply(corrections: mappings, to: once), once)
    }

    private static func testCorrectionWhoseReplacementContainsTheHeardFormIsAppliedOnce() {
        // Corrections are enforced again on Smart cleanup's output, which
        // already contains them.
        let mappings = TranscriptTidier.CorrectionMapping.parse("""
        Rao -> Priya Rao
        team -> the team
        deck -> pitch deck v2
        """)
        let once = TranscriptTidier.apply(corrections: mappings, to: "ask Rao if team has the deck")
        expectEqual(once, "ask Priya Rao if the team has the pitch deck v2")
        expectEqual(TranscriptTidier.apply(corrections: mappings, to: once), once)
        // A second, separate mention is still corrected.
        expectEqual(TranscriptTidier.apply(corrections: mappings, to: "Priya Rao and Rao"), "Priya Rao and Priya Rao")
    }

    private static func testFillers() {
        let cases = [
            ("Um I think we should ship it.", "I think we should ship it."),
            ("I, uh, think this works", "I think this works"),
            ("I—uh—think this works", "I think this works"),
            ("uh uhm erm", ""),
            // A capitalised filler opened the sentence; its capital moves on.
            ("UH, hello", "Hello"),
            ("That was yummy and the umbra moved.", "That was yummy and the umbra moved.")
        ]
        expectCases(cases)
        testFillerPunctuationAndCapitals()
        testHesitationSounds()
    }

    /// Removing a filler used to leave its comma behind for later regexes,
    /// which turned "fast. Um, without" into "fast., without" -> "fast, without".
    private static func testFillerPunctuationAndCapitals() {
        let cases = [
            ("That was fast. Um, without sacrificing quality", "That was fast. Without sacrificing quality"),
            ("Uh, hello there", "Hello there"),
            ("because uh, it is like uh, independent", "because it is like independent"),
            ("I, uh, think", "I think"),
            ("Is it ready? Uh, maybe tomorrow.", "Is it ready? Maybe tomorrow."),
            ("Um, uh, so the plan is set.", "So the plan is set."),
            // Lowercase fillers carry no capital to hand on.
            ("um, hello", "hello"),
            ("we shipped it. um, then we rested", "we shipped it. then we rested"),
            // A filler mid-sentence never capitalises the next word.
            ("I think, um, we should go", "I think we should go"),
            ("Ready. Uh.", "Ready.")
        ]
        expectCases(cases)
        for (input, _) in cases {
            let once = TranscriptTidier.tidy(input)
            expectEqual(TranscriptTidier.tidy(once), once)
        }
    }

    private static func testHesitationSounds() {
        let cases = [
            ("Hmm, let me check.", "Let me check."),
            ("hm I am not sure", "I am not sure"),
            ("Mmm, that works", "That works"),
            ("Ehm, the build is green", "The build is green"),
            ("ahm we can try", "we can try")
        ]
        expectCases(cases)
        // Real words and units are never fillers.
        let unchanged = [
            "Cut it to 5 mm.",
            "Ah, I see.",
            "Eh, maybe.",
            "Oh, right.",
            "Okay, like I said, well, so be it.",
            "The hmmm sound is fine."
        ]
        for input in unchanged { expectEqual(TranscriptTidier.tidy(input), input) }
    }

    private static func testSafeRepeatedWordsAndStutters() {
        let cases = [
            ("I I think the the build works", "I think the build works"),
            ("we we we should go", "we should go"),
            ("th- the release is ready", "the release is ready"),
            ("I w- want this", "I want this")
        ]
        expectCases(cases)
    }

    private static func testMeaningfulSpeechIsPreserved() {
        let unchanged = [
            "This is very very important.",
            "I like the first design.",
            "Use uh_value and umbraColor.",
            "Visit https://example.com/a--b.",
            "हाँ यह बहुत बहुत ज़रूरी है।",
            "The go-go release is intentional."
        ]
        for input in unchanged { expectEqual(TranscriptTidier.tidy(input), input) }
    }

    private static func testWhitespaceAndPunctuation() {
        let cases = [
            ("  hello   world  ", "hello world"),
            ("hello , world !", "hello, world!"),
            ("um, hello", "hello"),
            ("hello, uh", "hello")
        ]
        expectCases(cases)
    }

    private static func testCorrectionParsing() {
        let parsed = TranscriptTidier.CorrectionMapping.parse("""
        # Personal vocabulary
        mega phone -> Megaphone
        jason => JSON
        cube air → Kuber
        bad line
         -> missing
        MEGA PHONE -> duplicate
        too -> many -> arrows
        """)
        expectEqual(parsed, [
            .init(spoken: "mega phone", replacement: "Megaphone"),
            .init(spoken: "jason", replacement: "JSON"),
            .init(spoken: "cube air", replacement: "Kuber")
        ])

        // A plain ">" works, and quotes copied from the example are ignored (#18).
        let lenient = TranscriptTidier.CorrectionMapping.parse("""
        versel > Vercel
        “cuban eats → Kubernetes”
        "next" -> "Next.js"
        """)
        expectEqual(lenient, [
            .init(spoken: "versel", replacement: "Vercel"),
            .init(spoken: "cuban eats", replacement: "Kubernetes"),
            .init(spoken: "next", replacement: "Next.js")
        ])
    }

    private static func testCorrectionApplication() {
        let mappings = TranscriptTidier.CorrectionMapping.parse("""
        mega phone -> Megaphone
        jason -> JSON
        see plus plus -> C++
        """)
        expectEqual(
            TranscriptTidier.tidy("Use mega   phone with jason and see plus plus.", corrections: mappings),
            "Use Megaphone with JSON and C++."
        )
        expectEqual(
            TranscriptTidier.tidy("The megaphone uses jsonValue.", corrections: mappings),
            "The megaphone uses jsonValue."
        )
    }

    private static func testReplacementTextIsNotProcessedAgain() {
        let mappings = TranscriptTidier.CorrectionMapping.parse("""
        visual studio code -> VS Code
        code -> CODE
        """)
        expectEqual(TranscriptTidier.tidy("Open visual studio code.", corrections: mappings), "Open VS Code.")
    }

    private static func testIdempotence() {
        let inputs = [
            "Um I I think, uh, th- the build works.",
            "This is very very important.",
            "hello , world !"
        ]
        for input in inputs {
            let once = TranscriptTidier.tidy(input)
            expectEqual(TranscriptTidier.tidy(once), once)
        }
    }

    private static func expectCases(_ cases: [(String, String)]) {
        for (input, expected) in cases {
            expectEqual(TranscriptTidier.tidy(input), expected)
        }
    }

    private static func expectEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        if actual != expected {
            fatalError("\(file):\(line): expected \(String(describing: expected)), got \(String(describing: actual))")
        }
    }
}
