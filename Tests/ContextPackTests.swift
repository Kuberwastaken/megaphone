import Foundation

enum ContextPackTests {
    static func run() {
        testStoredPacksFromBeforeAliasesStillDecode()
        testAliasesRoundTrip()
        testAliasCorrectionsComeFromActivePacks()
        testTheUsersOwnCorrectionOverridesAnAlias()
        testBuiltInPackContentsAlwaysComeFromTheCatalog()
        testUserPacksKeepTheirSavedContents()
        testFreshInstallAndUnreadableStateUseTheCatalog()
        testTogglesSurviveAReload()
        testAliasesAndTheCorrectorCompose()
        testEveryCatalogAliasIsSafe()
        testTheCatalogKnowsTheReportedMishearing()
        testTheCatalogIsWellFormed()
        testTheCatalogCoversTheMainDomains()
        testPhrasesPeopleSaySurviveEveryPack()
        testCatalogAliasesFixTheirMishearings()
        testStackedPacksShareTheRecogniserHints()
        if !failures.isEmpty {
            fatalError("ContextPackTests: \(failures.count) failed\n" + failures.joined(separator: "\n"))
        }
    }

    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition { failures.append("  line \(line): \(message)") }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected { failures.append("  line \(line): expected \(expected), got \(actual)") }
    }

    private typealias Alias = ContextPack.Alias

    // MARK: - Aliases

    private static func testStoredPacksFromBeforeAliasesStillDecode() {
        // Exactly what the previous release wrote to UserDefaults.
        let stored = """
        [{"id":"software","name":"Software & Engineering","terms":["cache","Kubernetes"],\
        "appBundleIDs":["com.microsoft.VSCode"],"urlPatterns":[],"enabled":false,"alwaysOn":true,"isBuiltIn":true}]
        """
        let packs = try? JSONDecoder().decode([ContextPack].self, from: Data(stored.utf8))
        expectEqual(packs?.count, 1)
        expectEqual(packs?.first?.aliases, [])
        expectEqual(packs?.first?.enabled, false)
        expectEqual(packs?.first?.alwaysOn, true)
        expectEqual(packs?.first?.terms, ["cache", "Kubernetes"])
    }

    private static func testAliasesRoundTrip() {
        let pack = ContextPack(id: "ai", name: "AI", terms: ["Claude Code"],
                               aliases: [Alias(heard: "cloud code", written: "Claude Code")])
        let data = try! JSONEncoder().encode([pack])
        expectEqual(try? JSONDecoder().decode([ContextPack].self, from: data), [pack])
    }

    private static func testAliasCorrectionsComeFromActivePacks() {
        let ai = ContextPack(id: "ai", name: "AI", terms: ["Claude Code", "PyTorch"], aliases: [
            Alias(heard: "cloud code", written: "Claude Code"),
            Alias(heard: "pie torch", written: "PyTorch"),
        ])
        let other = ContextPack(id: "other", name: "Other", terms: ["Example"], aliases: [
            // Same heard phrase in a later pack: the first active pack wins.
            Alias(heard: "Cloud Code", written: "Something Else"),
            Alias(heard: "engine x", written: "nginx"),
        ])
        let mappings = PackResolver.aliasCorrections(packs: [ai, other], userCorrections: [])
        expectEqual(mappings.map(\.spoken), ["cloud code", "pie torch", "engine x"])
        expectEqual(mappings.map(\.replacement), ["Claude Code", "PyTorch", "nginx"])
        expectEqual(PackResolver.aliasCorrections(packs: [], userCorrections: []), [])
    }

    private static func testTheUsersOwnCorrectionOverridesAnAlias() {
        // A user who writes their own rule for the same heard phrase — even
        // one that keeps it as is — has said what they mean by it.
        let ai = ContextPack(id: "ai", name: "AI", terms: ["Claude Code"], aliases: [
            Alias(heard: "cloud code", written: "Claude Code"),
        ])
        let own = TranscriptTidier.CorrectionMapping.parse("Cloud  Code -> cloud code")
        expectEqual(PackResolver.aliasCorrections(packs: [ai], userCorrections: own), [])
    }

    // MARK: - Store

    private static let storageKey = "context_packs_v1"

    /// A throwaway defaults domain holding `packs` as an earlier release
    /// would have saved them.
    private static func defaults(saving packs: [ContextPack]?) -> (UserDefaults, String) {
        let suite = "ContextPackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        if let packs { defaults.set(try! JSONEncoder().encode(packs), forKey: storageKey) }
        return (defaults, suite)
    }

    private static func testBuiltInPackContentsAlwaysComeFromTheCatalog() {
        let catalogSoftware = ContextPackCatalog.builtIn.first { $0.id == "software" }!
        // A copy saved by an older release: stale contents, user's choices.
        var stale = catalogSoftware
        stale.name = "Old Name"
        stale.terms = ["cache"]
        stale.aliases = []
        stale.appBundleIDs = ["com.example.retired"]
        stale.urlPatterns = ["retired.example.com"]
        stale.enabled = false
        stale.alwaysOn = true
        // A built-in pack that has since been dropped from the catalog.
        let retired = ContextPack(id: "retired-pack", name: "Retired", terms: ["gone"])
        let (defaults, suite) = defaults(saving: [retired, stale])
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ContextPackStore(defaults: defaults)
        let software = store.packs.first { $0.id == "software" }
        expectEqual(software?.name, catalogSoftware.name)
        expectEqual(software?.terms, catalogSoftware.terms)
        expectEqual(software?.aliases, catalogSoftware.aliases)
        expectEqual(software?.appBundleIDs, catalogSoftware.appBundleIDs)
        expectEqual(software?.urlPatterns, catalogSoftware.urlPatterns)
        expectEqual(software?.enabled, false)
        expectEqual(software?.alwaysOn, true)
        // Packs shipped since are added; retired ones are not resurrected.
        expectEqual(store.packs.map(\.id), ContextPackCatalog.builtIn.map(\.id))
    }

    private static func testUserPacksKeepTheirSavedContents() {
        let mine = ContextPack(id: "user-1", name: "My Team", terms: ["Acme Widget", "Zorblax"],
                               enabled: true, alwaysOn: true, isBuiltIn: false)
        let (defaults, suite) = defaults(saving: [ContextPackCatalog.builtIn[0], mine])
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ContextPackStore(defaults: defaults)
        expectEqual(store.packs.first { $0.id == "user-1" }, mine)
        expectEqual(store.packs.last?.id, "user-1")
    }

    private static func testFreshInstallAndUnreadableStateUseTheCatalog() {
        let (empty, emptySuite) = defaults(saving: nil)
        defer { empty.removePersistentDomain(forName: emptySuite) }
        expectEqual(ContextPackStore(defaults: empty).packs, ContextPackCatalog.builtIn)

        let (garbled, garbledSuite) = defaults(saving: nil)
        defer { garbled.removePersistentDomain(forName: garbledSuite) }
        garbled.set(Data("not json".utf8), forKey: storageKey)
        expectEqual(ContextPackStore(defaults: garbled).packs, ContextPackCatalog.builtIn)
    }

    private static func testTogglesSurviveAReload() {
        let (defaults, suite) = defaults(saving: nil)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ContextPackStore(defaults: defaults)
        store.setEnabled(false, for: "design")
        store.setAlwaysOn(true, for: "ai")

        let reloaded = ContextPackStore(defaults: defaults)
        expectEqual(reloaded.packs.first { $0.id == "design" }?.enabled, false)
        expectEqual(reloaded.packs.first { $0.id == "ai" }?.alwaysOn, true)
        expectEqual(reloaded.packs.first { $0.id == "ai" }?.enabled, true)
    }

    // MARK: - Aliases in dictation

    /// Common English words, including the ones tech terms are misheard as.
    /// A single-word alias may never start from one of these: a fuzzy
    /// matcher leaves real words alone for good reason, and an alias would
    /// rewrite every honest use of them.
    private static let commonWords: Set<String> = Set("""
    the be to of and a in that have i it for not on with he as you do at this but his by from they we say her \
    she or an will my one all would there their what so up out if about who get which go me when make can like \
    time no just him know take people into year your good some could them see other than then now look only \
    come its over think also back after use two how our work first well way even new want because any these \
    give day most us is are was were been has had did does said made went got came took saw knew need should \
    may might must very much many more less few little big small long short high low old young great right \
    wrong same different next last early late soon still again always never often here where why while before \
    between under around through during without within near far off down away together yes maybe please thanks \
    okay sure really actually already almost enough each every both either another such own house home school \
    world life hand part place case week company system program question number night point city story fact \
    month lot study book eye job word business issue side kind head service friend hour game line end member \
    law car room water area money moment team idea body information level office door health person art result \
    change morning reason research paper name thing man woman child state family student group country problem \
    help talk turn start show hear play run move live hold bring write sit stand lose pay meet set learn lead \
    watch follow stop create speak read allow add grow open walk win offer love buy wait serve send build stay \
    fall cut reach remain cloud code clawed claude cash cache jason json read me readme cube pie pi torch engine \
    sequel sink sync rust ruby swift go python java spark docker node view react angular express jest mocha \
    chat lang chain graph llama index whisper cursor copilot cohere anthropic sonnet haiku opus gemini mistral \
    rag token prompt agent model attention vector lambda bucket queue pipeline deploy branch commit merge review \
    ship test check mode free flow store post page phone file files today app apple window chrome stripe \
    spring post latex rest yarn snowflake looker tableau segment amplitude clay outreach buffer canva \
    jenkins vault consul helm pod pods mesh render heroku caddy grafana elastic iceberg delta jupiter notebook
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Phrases people genuinely say. No pack may ever claim one.
    private static let refusedHeardPhrases: Set<String> = [
        "cash", "jason", "read me", "red is", "my sequel", "no sequel", "weights and biases",
        "open code", "open router", "home brew", "pseudo", "queen", "laura", "dino",
    ]

    private static let isCommonWord: (String) -> Bool = { commonWords.contains($0.lowercased()) }

    /// The dictation order in `AppState.correctMisheardTerms`: pack aliases
    /// first, then the term corrector.
    private static func dictate(_ text: String, packs: [ContextPack]) -> String {
        let aliased = TranscriptTidier.apply(
            corrections: PackResolver.aliasCorrections(packs: packs, userCorrections: []),
            to: text
        )
        return TermCorrector.correct(aliased, userTerms: [], packTerms: PackResolver.mergedTerms(
            dictionary: [], packs: packs, limit: 600
        ), isOrdinary: isCommonWord, isEverydayTerm: isCommonWord)
    }

    private static func testAliasesAndTheCorrectorCompose() {
        let pack = ContextPack(id: "ai", name: "AI", terms: ["Claude Code", "GitHub", "ChatGPT", "PyTorch"], aliases: [
            Alias(heard: "cloud code", written: "Claude Code"),
            Alias(heard: "pie torch", written: "PyTorch"),
        ])
        // The alias fixes what the corrector must not; the corrector still
        // joins and recases what it already handled.
        let fixed = dictate("open cloud code and push to git hub, then ask chat gpt about pie torch", packs: [pack])
        expectEqual(fixed, "open Claude Code and push to GitHub, then ask ChatGPT about PyTorch")
        // Running the whole thing again changes nothing: neither step
        // re-applies to the other's output.
        expectEqual(dictate(fixed, packs: [pack]), fixed)
        expectEqual(dictate("Cloud Code is open", packs: [pack]), "Claude Code is open")
        // Whole words only, never across code-like punctuation.
        expectEqual(dictate("cd cloud-code and run cloudcode", packs: [pack]), "cd cloud-code and run cloudcode")
        // Without the alias the corrector leaves the real words alone.
        var noAliases = pack
        noAliases.aliases = []
        expectEqual(dictate("open cloud code now", packs: [noAliases]), "open cloud code now")
        // An inactive pack contributes nothing.
        expectEqual(dictate("open cloud code now", packs: []), "open cloud code now")
    }

    private static func testEveryCatalogAliasIsSafe() {
        for pack in ContextPackCatalog.builtIn {
            var heardInPack = Set<String>()
            for alias in pack.aliases {
                let label = "\(pack.id): \"\(alias.heard)\" -> \"\(alias.written)\""
                let words = alias.heard.split(separator: " ").map(String.init)
                expect(!words.isEmpty && words.joined(separator: " ") == alias.heard,
                       "\(label): heard side must be single-spaced words")
                expect(words.allSatisfy { $0.allSatisfy { $0.isLetter || $0.isNumber } },
                       "\(label): heard side must be plain words")
                expect(alias.heard == alias.heard.lowercased(), "\(label): heard side is written lowercase")
                if words.count == 1 {
                    expect(!commonWords.contains(alias.heard), "\(label): a single heard word must not be an English word")
                }
                expect(!refusedHeardPhrases.contains(alias.heard), "\(label): people say this and mean it")
                expect(alias.heard.lowercased() != alias.written.lowercased(), "\(label): changes only casing")
                expect(pack.terms.contains(alias.written), "\(label): written side must be one of the pack's terms")
                expect(heardInPack.insert(alias.heard).inserted, "\(label): heard twice in one pack")
                // The corrector already joins exact splits and fixes casing;
                // an alias for those would only be a second way to do it.
                let corrected = TermCorrector.correct(alias.heard, userTerms: [], packTerms: pack.terms,
                                                      isOrdinary: isCommonWord, isEverydayTerm: isCommonWord)
                expect(corrected != alias.written, "\(label): the term corrector already does this")
            }
        }
    }

    private static func testTheCatalogKnowsTheReportedMishearing() {
        // Reported: dictating into a terminal produced "cloud code".
        let inTerminal = PackResolver.packs(forApp: "com.apple.Terminal", url: nil,
                                            enabledPacks: ContextPackCatalog.builtIn)
        expectEqual(dictate("ask cloud code to fix the build", packs: inTerminal),
                    "ask Claude Code to fix the build")
        expectEqual(dictate("ask clawed code to fix the build", packs: inTerminal),
                    "ask Claude Code to fix the build")
        // Outside the apps the pack is for, the words are left as spoken.
        let inMail = PackResolver.packs(forApp: "com.apple.mail", url: nil, enabledPacks: ContextPackCatalog.builtIn)
        expectEqual(dictate("the cloud code review", packs: inMail), "the cloud code review")
    }

    // MARK: - Catalog

    /// What the corrector matches a term on: its letters and digits.
    private static func matchKey(_ term: String) -> String {
        term.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func testTheCatalogIsWellFormed() {
        let catalog = ContextPackCatalog.builtIn
        expectEqual(Set(catalog.map(\.id)).count, catalog.count)
        for pack in catalog {
            // Packs stack and the recogniser's hint list is capped, so a pack
            // that tries to hold a whole domain only crowds out the others.
            expect(pack.terms.count <= 120, "\(pack.id) has \(pack.terms.count) terms; keep it under 120")
            var keys = Set<String>()
            for term in pack.terms {
                expect(term == term.trimmingCharacters(in: .whitespacesAndNewlines) && !term.isEmpty,
                       "\(pack.id): \"\(term)\" is not trimmed")
                expect(keys.insert(matchKey(term)).inserted || matchKey(term).count < 2,
                       "\(pack.id): \"\(term)\" duplicates another term")
            }
            expectEqual(Set(pack.appBundleIDs).count, pack.appBundleIDs.count)
            expectEqual(Set(pack.urlPatterns).count, pack.urlPatterns.count)
            for pattern in pack.urlPatterns {
                expect(PackResolver.urlMatches(pattern, "https://" + pattern.replacingOccurrences(of: "*.", with: "x.")),
                       "\(pack.id): pattern \(pattern) does not match its own site")
            }
            expect(pack.isBuiltIn && pack.enabled && !pack.alwaysOn, "\(pack.id) ships enabled and app-scoped")
        }
    }

    private static func testTheCatalogCoversTheMainDomains() {
        let ids = Set(ContextPackCatalog.builtIn.map(\.id))
        for id in ["software", "ai", "marketing", "data", "devops"] {
            expect(ids.contains(id), "missing the \(id) pack")
        }
        let packs = Dictionary(uniqueKeysWithValues: ContextPackCatalog.builtIn.map { ($0.id, $0) })
        let expected: [String: [String]] = [
            "software": ["kubectl", "PostgreSQL", "TypeScript", "Next.js", "FastAPI"],
            "ai": ["Claude Code", "ChatGPT", "Anthropic", "LangChain", "Ollama", "RLHF"],
            "marketing": ["SEO", "CAC", "LTV", "ROAS", "CTR", "HubSpot", "GA4"],
            "data": ["Snowflake", "BigQuery", "dbt", "Tableau", "p-value", "DuckDB"],
            "devops": ["Terraform", "CloudWatch", "GitHub Actions", "Datadog", "OpenTelemetry"],
        ]
        for (id, terms) in expected {
            for term in terms {
                expect(packs[id]?.terms.contains(term) == true, "\(id) should know \(term)")
            }
        }
        // The reported terminal mishearing is fixed in every terminal the
        // software pack already switches on in.
        let ai = packs["ai"]
        for terminal in ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty"] {
            expect(ai?.appBundleIDs.contains(terminal) == true, "ai pack should switch on in \(terminal)")
        }
    }

    private static func testPhrasesPeopleSaySurviveEveryPack() {
        // Every pack active at once, every word treated as one the spell
        // checker knows: only aliases and exact joins could change these,
        // and none may.
        let everything = ContextPackCatalog.builtIn
        let terms = PackResolver.mergedTerms(dictionary: [], packs: everything, limit: 5000)
        let aliases = PackResolver.aliasCorrections(packs: everything, userCorrections: [])
        var changed: [String] = []
        for sentence in [
            "let me open code review now", "the home brew is ready", "open router settings",
            "tune the weights and biases of the model", "save some cash", "Jason will read me the notes",
            "the button is red is that fine", "my sequel comes out soon", "there is no sequel",
            "the client is happy", "pull me the latest numbers", "we go to market next month",
            "at the back end of the year", "the queen spoke", "a pseudo random seed",
            "the cloud is down", "engine running", "the cube is blue", "a pie chart", "keep it in sync",
            "lambda functions", "the long tail of the cat", "we will view the files", "an open rate limit",
            "roll back the release", "I am on call this week", "we rented a lake house",
            "the blue green logo",
        ] {
            let aliased = TranscriptTidier.apply(corrections: aliases, to: sentence)
            // No term counts as everyday, so every exact join is allowed.
            let fixed = TermCorrector.correct(aliased, userTerms: [], packTerms: terms,
                                              isOrdinary: { _ in true }, isEverydayTerm: { _ in false })
            if fixed != sentence { changed.append("\(sentence) -> \(fixed)") }
        }
        expectEqual(changed, [])
    }

    private static func testCatalogAliasesFixTheirMishearings() {
        // Each alias, said mid-sentence in the pack it belongs to.
        for pack in ContextPackCatalog.builtIn {
            for alias in pack.aliases {
                expectEqual(dictate("so \(alias.heard) then", packs: [pack]), "so \(alias.written) then")
            }
        }
    }

    private static func testStackedPacksShareTheRecogniserHints() {
        // Each pack leads with its most-misheard terms; when several are
        // active and the cap bites, every pack gets its leaders in rather
        // than the first pack taking every slot.
        let code = ContextPack(id: "code", name: "Code", terms: ["kubectl", "nginx", "Postgres", "Redis"])
        let ai = ContextPack(id: "ai", name: "AI", terms: ["Claude Code", "Ollama", "Redis"])
        expectEqual(
            PackResolver.biasingTerms(manual: ["Acme"], packs: [code, ai], learned: ["Zorblax"], limit: 5),
            ["Acme", "kubectl", "Claude Code", "nginx", "Zorblax"]
        )
        // With room to spare, everything fits once, learned words last.
        expectEqual(
            PackResolver.biasingTerms(manual: [], packs: [code, ai], learned: ["Zorblax"], limit: 50),
            ["kubectl", "Claude Code", "nginx", "Ollama", "Postgres", "Redis", "Zorblax"]
        )
        // In a terminal, the reported product name reaches the recogniser.
        let inTerminal = PackResolver.packs(forApp: "com.apple.Terminal", url: nil,
                                            enabledPacks: ContextPackCatalog.builtIn)
        let hints = PackResolver.biasingTerms(manual: [], packs: inTerminal, learned: [], limit: 55)
        expect(hints.contains("Claude Code"), "Claude Code should be a recogniser hint in a terminal")
    }
}
