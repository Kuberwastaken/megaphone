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
}
