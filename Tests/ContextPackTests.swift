import Foundation

enum ContextPackTests {
    static func run() {
        testStoredPacksFromBeforeAliasesStillDecode()
        testAliasesRoundTrip()
        testAliasCorrectionsComeFromActivePacks()
        testTheUsersOwnCorrectionOverridesAnAlias()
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
}
