import Foundation

enum TermCorrectorTests {
    static func run() {
        testEverydayWordsSurviveEveryBuiltInPack()
        testReportedRewritesStayPut()
        testContractionsAreNeverSplit()
        testCodeLikeTokensAreLeftAlone()
        testSpansNeverCrossPunctuation()
        testFunctionWordsNeverJoinIntoATerm()
        testEverydayWordsNeverMergeIntoANearbyTerm()
        testKnownNamesAreNotRewritten()
        testTheUsersOwnTermsAreAlwaysTargets()
        testMisheardNonWordsAreFixed()
        testSplitTermsAreJoined()
        testInflectedCompoundsKeepTheirEnding()
        testCanonicalCasing()
        testAmbiguousMatchAbstains()
        testShortWordsAndShortTermsAreSkipped()
        testSeparatorsAndSurroundingTextArePreserved()
        testUnfamiliarLanguageIsNotTreatedAsMishearing()
        testATermIsNotGluedToTheWordAfterIt()
        testEverydayWordsAreNotJoinedIntoEverydayTerms()
        testNearbyNamesAreLeftAlone()
        testMixedScriptWordsKeepEveryCharacter()
        testCasingFollowsTheText()
        testAnyTextSurvivesUnchangedWhenNothingMatches()
        testAFlaggedPhraseIsNotAListOfUnknownWords()
        if !failures.isEmpty {
            fatalError("TermCorrectorTests: \(failures.count) failed\n" + failures.joined(separator: "\n"))
        }
    }

    /// Collected rather than trapping on the first one, so a change to the
    /// matcher shows every sentence it altered at once.
    private static var failures: [String] = []

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected { failures.append("  line \(line): expected \(expected), got \(actual)") }
    }

    /// The 300 most frequent English words plus every word reported as
    /// rewritten. A stand-in for the system spell checker: all are ordinary.
    private static let everydayWords: [String] = """
    the be to of and a in that have i it for not on with he as you do at this but his by from they we say her \
    she or an will my one all would there their what so up out if about who get which go me when make can like \
    time no just him know take people into year your good some could them see other than then now look only \
    come its over think also back after use two how our work first well way even new want because any these \
    give day most us is are was were been has had did does said says made went got came took saw knew thought \
    looked wanted used found gave told asked seemed felt tried left called need needed should may might must \
    shall very much many more less few little big small long short high low old young great right wrong same \
    different next last early late later soon still again always never often sometimes here where why while \
    before between under around through during without within along across behind beyond near far off down \
    away together yes maybe please thanks thank hello okay sure really actually probably already almost enough \
    quite rather too each every both either neither another such own house home school world life hand part \
    place case week company system program question government number night point city story fact month lot \
    study book eye job word business issue side kind head service friend father mother hour game line end \
    member law car room water area money moment team idea body information parent face level office door \
    health person art war history party result change morning reason research girl guy food power price paper \
    name thing things man woman child children state family student group country problem help talk turn start \
    show hear play run move live believe hold bring happen write provide sit stand lose pay meet include \
    continue set learn lead understand watch follow stop create speak read allow add spend grow open walk win \
    offer remember love consider appear buy wait serve die send expect build stay fall cut reach kill remain \
    by bay boy white rate wrote past paste star score sees apply appeal string wind cloud clause cloudy crime \
    charm strip strike strap store post device version better results payment page door phone files today \
    code app matches cash rest lama evil mode free flow test check deploy branch commit merge review ship
    """.split(whereSeparator: \.isWhitespace).map(String.init)

    private static let everyday = Set(everydayWords)
    private static let isEveryday: (String) -> Bool = { everyday.contains($0.lowercased()) }
    private static let nothingIsOrdinary: (String) -> Bool = { _ in false }

    private static func correct(
        _ text: String,
        _ vocabulary: [String],
        isOrdinary: (String) -> Bool = isEveryday,
        userTerms: [String] = []
    ) -> String {
        TermCorrector.correct(text, userTerms: userTerms, packTerms: vocabulary,
                              isOrdinary: isOrdinary, isEverydayTerm: isOrdinary)
    }

    /// The system spell checker knows most product names ("Kubernetes",
    /// "Docker"), so tests that model it must too.
    private static let lexicon: Set<String> = [
        "kubernetes", "docker", "postgres", "dataset", "datasets", "checkpoint", "checkpoints", "webhook",
        "runway", "sketch", "rust", "slack", "tableau", "table", "pivot", "sheet", "stack", "trace",
        "point", "three", "doc", "tone", "quarter", "fine", "tune", "email", "web", "book", "reading",
        "data", "sets", "check", "run", "faster", "send", "asked", "prompt", "wrote", "cache", "sized",
        "peer", "review", "due", "diligence", "value", "low", "means", "clustering", "works", "model",
        "fresh", "disk", "portal", "ask", "today", "upload", "ping", "is", "the", "let", "me", "in",
        "for", "that", "a", "i", "am", "these", "way", "now", "or", "and", "too", "to", "it", "about",
        "we", "need", "will", "p", "k", "m", "s", "ed", "ing",
    ]
    private static let knowsLexicon: (String) -> Bool = { lexicon.contains($0.lowercased()) }

    private static let everyPackTerm = ContextPackCatalog.builtIn.flatMap(\.terms)
    /// Terms the 1.4.1 learner really activated on users' Macs (issue #23).
    private static let junkTerms = [
        "Ma", "USA", "Could", "Buy", "Write", "Post", "Store", "saas", "Latex",
        "Apple", "Spring", "Window", "Claude", "Chrome", "Stripe", "macOS", "API", "CUDA",
    ]

    private static func testEverydayWordsSurviveEveryBuiltInPack() {
        let vocabulary = everyPackTerm + junkTerms
        var rewritten: [String] = []
        for word in everydayWords {
            let sentence = "so \(word) then"
            if correct(sentence, vocabulary) != sentence { rewritten.append(word) }
        }
        expectEqual(rewritten, [])
    }

    private static func testReportedRewritesStayPut() {
        // The regression sentence proposed in issue #23.
        let text = "I left my phone by the door, would you use it to write a post?"
        expectEqual(correct(text, ["Ma", "USA", "Could", "Buy", "Write", "Post"], isOrdinary: { _ in true }), text)
        // Real 1.4.1 output: "cloud code" became "Claude CUDA", "app" became
        // "API", "matches" became "macOS", "benchmarks" lost its plural.
        let spoken = "open cloud code so the app matches the benchmarks"
        expectEqual(correct(spoken, everyPackTerm + junkTerms + ["benchmark"]), spoken)
    }

    private static func testContractionsAreNeverSplit() {
        // "couldn" / "wasn" / "isn" are not dictionary words on their own, so
        // a tokenizer that splits at the apostrophe makes them look misheard.
        let vocabulary = ["Could", "WASM", "ISO", "Docs", "Aaron", "Havent"]
        for text in ["I couldn't do it", "it wasn't ready", "this isn't right", "she doesn't know",
                     "they aren't here", "we haven’t shipped"] {
            expectEqual(correct(text, vocabulary, isOrdinary: nothingIsOrdinary), text)
        }
        // A possessive is still the word itself.
        expectEqual(correct("update kubernetes's config", ["Kubernetes"], isOrdinary: nothingIsOrdinary),
                    "update Kubernetes's config")
    }

    private static func testCodeLikeTokensAreLeftAlone() {
        let vocabulary = ["Kaggle", "Redis", "Postgres", "Freshdesk"]
        for text in ["mail kagle@example.com now", "see kagle.com/redes for it", "set redes_url first",
                     "run --postgras today", "open ~/kagle/notes", "the #kagle channel", "use redes2 here"] {
            expectEqual(correct(text, vocabulary, isOrdinary: nothingIsOrdinary), text)
        }
    }

    private static func testSpansNeverCrossPunctuation() {
        let vocabulary = ["roadmap", "Freshdesk", "dataset"]
        expectEqual(correct("look at the road. Map it out", vocabulary), "look at the road. Map it out")
        expectEqual(correct("keep it fresh, desk work later", vocabulary), "keep it fresh, desk work later")
        expectEqual(correct("the data\nset the flag", vocabulary), "the data\nset the flag")
    }

    private static func testFunctionWordsNeverJoinIntoATerm() {
        let vocabulary = ["Redis", "async", "DOI", "standup", "inbound", "MySQL"]
        for text in ["the button is red is that fine", "we need a sync with them", "what do I do",
                     "please stand up now", "walk in bound for home", "this is my SQL query"] {
            expectEqual(correct(text, vocabulary), text)
        }
    }

    private static func testEverydayWordsNeverMergeIntoANearbyTerm() {
        // Two real words one edit away from a term are far more likely to be
        // what was said than a mishearing of it.
        let vocabulary = ["dataset", "localhost", "Postgres", "middleware", "throughput", "ledger"]
        let ordinaryTerms: Set<String> = ["dataset", "ledger"]
        let isOrdinary: (String) -> Bool = { everyday.contains($0.lowercased()) || ordinaryTerms.contains($0.lowercased()) }
        for text in [
            // The recogniser knows "dataset"; had it been said, it would be here.
            "the date set for the launch",
            // Close in spelling but they do not sound alike.
            "the local cost is high", "the post goes live",
            "stuck in the middle are we done", "I went through but it failed",
            // An unknown word is not pulled toward an everyday pack term.
            "ask Leder about it",
        ] {
            expectEqual(correct(text, vocabulary, isOrdinary: isOrdinary), text)
        }
    }

    private static func testKnownNamesAreNotRewritten() {
        // A name the spell checker knows is ordinary, however close it is to
        // a vocabulary term.
        let names: Set<String> = ["lara", "laura", "jason", "clyde"]
        let knowsNames: (String) -> Bool = { everyday.contains($0.lowercased()) || names.contains($0.lowercased()) }
        let vocabulary = ["LoRA", "JSON", "Claude"]
        for text in ["ask Lara about it", "Laura sent the file", "Jason will review", "Clyde is out today"] {
            expectEqual(correct(text, vocabulary, isOrdinary: knowsNames), text)
        }
    }

    private static func testTheUsersOwnTermsAreAlwaysTargets() {
        // People teach macOS their own name, so the spell checker calls it
        // an everyday word — and it is exactly the word they added to the
        // Dictionary because it keeps being misheard.
        let knowsTheName: (String) -> Bool = { everyday.contains($0.lowercased()) || $0.lowercased() == "kuber" }
        expectEqual(
            TermCorrector.correct("ask Kubir about it", userTerms: ["Kuber"], packTerms: [], isOrdinary: knowsTheName, isEverydayTerm: knowsTheName),
            "ask Kuber about it"
        )
        // A lowercase everyday word shipped in a pack is exact-match only.
        let knowsLedger: (String) -> Bool = { everyday.contains($0.lowercased()) || $0.lowercased() == "ledger" }
        expectEqual(
            TermCorrector.correct("ask Leder about it", userTerms: [], packTerms: ["ledger"], isOrdinary: knowsLedger, isEverydayTerm: knowsLedger),
            "ask Leder about it"
        )
        // The user's spelling wins when a pack lists the same term.
        expectEqual(
            TermCorrector.correct("open git hub", userTerms: ["GitHub"], packTerms: ["Github"], isOrdinary: isEveryday, isEverydayTerm: isEveryday),
            "open GitHub"
        )
    }

    private static func testMisheardNonWordsAreFixed() {
        let vocabulary = ["Kaggle", "Kuber", "Qwen", "Kubernetes", "abliteration"]
        expectEqual(correct("upload it to Cagle today", vocabulary), "upload it to Kaggle today")
        expectEqual(correct("ask Kubir about it", vocabulary), "ask Kuber about it")
        expectEqual(correct("run the Quen model", vocabulary), "run the Qwen model")
        expectEqual(correct("deploy on Kubernetis now", vocabulary), "deploy on Kubernetes now")
        expectEqual(correct("try ablitteration first", vocabulary), "try abliteration first")
    }

    private static func testSplitTermsAreJoined() {
        let vocabulary = ["Freshdesk", "GitHub", "TypeScript", "Kubernetes", "fine-tuning", "Hugging Face", "dataset"]
        // An exact join.
        expectEqual(correct("push it to git hub now", vocabulary), "push it to GitHub now")
        expectEqual(correct("written in type script", vocabulary), "written in TypeScript")
        expectEqual(correct("start fine tuning today", vocabulary), "start fine-tuning today")
        expectEqual(correct("load the data set first", vocabulary), "load the dataset first")
        // …but not when the spell checker says the joined word is an everyday
        // one: both spellings are then correct, and "data sets the tone" is
        // not about datasets.
        expectEqual(correct("load the data set first", vocabulary, isOrdinary: knowsLexicon), "load the data set first")
        expectEqual(correct("load the data set first", [], isOrdinary: knowsLexicon, userTerms: ["dataset"]),
                    "load the dataset first")
        // A near join.
        expectEqual(correct("we use the fresh disk portal", vocabulary), "we use the Freshdesk portal")
        expectEqual(correct("deploy on cuber netes", vocabulary), "deploy on Kubernetes")
        // A multi-word term keeps its spacing and gets its casing.
        expectEqual(correct("it is on hugging face now", vocabulary), "it is on Hugging Face now")
    }

    private static func testInflectedCompoundsKeepTheirEnding() {
        let vocabulary = ["checkpoint", "benchmark", "webhook", "dataset"]
        expectEqual(correct("save the check points", vocabulary), "save the checkpoints")
        expectEqual(correct("two web hooks fired", vocabulary), "two webhooks fired")
        // A correctly spelled inflection of a term is not "corrected" back.
        expectEqual(correct("run the benchmarks and datasets", vocabulary), "run the benchmarks and datasets")
    }

    private static func testCanonicalCasing() {
        let vocabulary = ["GitHub", "JSON", "Kubernetes", "Rust", "Sketch", "Claude", "cache"]
        expectEqual(correct("push to github and parse the json", vocabulary), "push to GitHub and parse the JSON")
        expectEqual(correct("kubernetes and claude", vocabulary), "Kubernetes and Claude")
        // An everyday word that happens to be a product name keeps its case.
        let ordinary: Set<String> = ["rust", "sketch", "cache", "the", "will", "let", "me", "this"]
        let isOrdinary: (String) -> Bool = { ordinary.contains($0) }
        expectEqual(correct("the pipe will rust", vocabulary, isOrdinary: isOrdinary), "the pipe will rust")
        expectEqual(correct("let me sketch this", vocabulary, isOrdinary: isOrdinary), "let me sketch this")
        // Already right: untouched, including a sentence-initial capital.
        expectEqual(correct("Cache the JSON on GitHub", vocabulary), "Cache the JSON on GitHub")
    }

    private static func testAmbiguousMatchAbstains() {
        // "Mera" sounds like both names and is about as close to each;
        // guessing would be wrong half the time.
        expectEqual(correct("ping Mera today", ["Meera", "Mira"]), "ping Mera today")
        // With a single candidate the fix is unambiguous.
        expectEqual(correct("ping Ankeeta today", ["Ankita"]), "ping Ankita today")
    }

    private static func testShortWordsAndShortTermsAreSkipped() {
        expectEqual(correct("the Mah file", ["Ma"], isOrdinary: nothingIsOrdinary), "the Mah file")
        expectEqual(correct("try Usb now", ["USA"], isOrdinary: nothingIsOrdinary), "try Usb now")
        expectEqual(correct("a Jwx token", ["JWT"], isOrdinary: nothingIsOrdinary), "a Jwx token")
    }

    private static func testUnfamiliarLanguageIsNotTreatedAsMishearing() {
        // When the spell checker rejects much of a passage it does not know
        // the language being spoken, and "unknown word" stops meaning
        // "misheard".
        expectEqual(TermCorrector.spellCheckIsInformative(unknownWords: 1, totalWords: 20), true)
        expectEqual(TermCorrector.spellCheckIsInformative(unknownWords: 9, totalWords: 20), false)
        // Too short to judge: a two-word dictation of two misheard names.
        expectEqual(TermCorrector.spellCheckIsInformative(unknownWords: 2, totalWords: 2), true)
    }

    private static func testATermIsNotGluedToTheWordAfterIt() {
        let vocabulary = ["dataset", "prompt", "checkpoint", "cache"]
        for text in ["send the dataset Ed asked for", "the prompt Ed wrote", "the checkpoint ING published",
                     "is the cache S or M sized"] {
            expectEqual(correct(text, vocabulary), text)
            expectEqual(correct(text, vocabulary, isOrdinary: knowsLexicon), text)
        }
    }

    private static func testEverydayWordsAreNotJoinedIntoEverydayTerms() {
        let vocabulary = ["checkpoint", "dataset", "fine-tune", "webhook", "runway", "Kubernetes"]
        for text in ["let me check point three in the doc", "the data sets the tone for the quarter",
                     "that is a fine tone for the email", "the web book I am reading",
                     "these run way faster now"] {
            expectEqual(correct(text, vocabulary, isOrdinary: knowsLexicon), text)
        }
        // A split with a non-word in it is still a mishearing…
        expectEqual(correct("deploy on cuber netes", vocabulary, isOrdinary: knowsLexicon), "deploy on Kubernetes")
        // …and two real words still join into a term the user added.
        expectEqual(correct("we use the fresh disk portal", [], isOrdinary: knowsLexicon, userTerms: ["Freshdesk"]),
                    "we use the Freshdesk portal")
        expectEqual(correct("we use the fresh disk portal", ["Freshdesk"], isOrdinary: knowsLexicon),
                    "we use the fresh disk portal")
    }

    private static func testNearbyNamesAreLeftAlone() {
        // A different person, one letter away from someone in the Dictionary.
        let people = ["Mehta", "Hive", "Qwen", "abliterated"]
        for text in ["ask Mehra about it", "open Hevo today", "Quan will review", "we need to abliterate the model"] {
            expectEqual(correct(text, [], isOrdinary: knowsLexicon, userTerms: people), text)
        }
        // A mishearing sounds the same as the term and is spelled close to it.
        expectEqual(correct("upload it to Cagle today", [], isOrdinary: knowsLexicon, userTerms: ["Kaggle"]),
                    "upload it to Kaggle today")
    }

    private static func testMixedScriptWordsKeepEveryCharacter() {
        let vocabulary = ["Kaggle", "webhook"]
        for text in ["Kaggle에 올려", "webhook을 추가해", "kaggle에 올려"] {
            expectEqual(correct(text, vocabulary, isOrdinary: nothingIsOrdinary, userTerms: ["Kaggle"]), text)
        }
    }

    private static func testCasingFollowsTheText() {
        // A one-letter word is a capital, not ALL CAPS.
        expectEqual(correct("P value is low", ["p-value"], isOrdinary: knowsLexicon), "P-value is low")
        expectEqual(correct("K means clustering works", [], isOrdinary: knowsLexicon, userTerms: ["k-means"]),
                    "K-means clustering works")
        // A lowercase term that already matches apart from case is left as typed.
        expectEqual(correct("Peer Review is due and Due Diligence too", ["peer review", "due diligence"],
                            isOrdinary: knowsLexicon),
                    "Peer Review is due and Due Diligence too")
        // Shouting is preserved.
        expectEqual(correct("OPEN FRESH DISK", [], isOrdinary: knowsLexicon, userTerms: ["freshdesk"]), "OPEN FRESHDESK")
    }

    private static func testAnyTextSurvivesUnchangedWhenNothingMatches() {
        let vocabulary = ["Zyxwvut"]
        for text in ["", " ", "\n\n", "a", "naïve café — “quoted”… ok?", "emoji 👩🏽‍💻 and 🇮🇳 flags",
                     "tabs\tand\u{00A0}non-breaking spaces", "日本語のテキスト", "العربية نص", "e\u{0301}clair",
                     "trailing space ", " leading", "x.y_z@a/b:c#d", "it's 5 o'clock — isn't it?"] {
            expectEqual(correct(text, vocabulary, isOrdinary: nothingIsOrdinary), text)
        }
    }

    private static func testAFlaggedPhraseIsNotAListOfUnknownWords() {
        // When the spell checker cannot tell which language a short text is
        // in, it flags the whole phrase as one range. That says nothing about
        // the individual words, so each is asked about on its own.
        let known: Set<String> = ["stack", "trace", "will", "do"]
        let unknown = TermCorrector.unknownWords(inFlagged: ["stack trace", "Kubir", "will do Cagle"],
                                                 isKnown: { known.contains($0.lowercased()) })
        expectEqual(unknown, ["Kubir", "Cagle"])
        // A single flagged token is taken at its word ("Kubernetes's").
        expectEqual(TermCorrector.unknownWords(inFlagged: ["kubernetes's"], isKnown: { _ in true }), ["kubernetes", "s"])
    }

    private static func testSeparatorsAndSurroundingTextArePreserved() {
        let vocabulary = ["Freshdesk", "Kaggle"]
        expectEqual(correct("Open fresh disk, then Cagle.  Done!", vocabulary), "Open Freshdesk, then Kaggle.  Done!")
        expectEqual(correct("", vocabulary), "")
        expectEqual(correct("nothing to fix here", []), "nothing to fix here")
        // Sentence-initial capital carries onto a lowercase term.
        expectEqual(correct("Data set looks fine", ["dataset"]), "Dataset looks fine")
    }
}
