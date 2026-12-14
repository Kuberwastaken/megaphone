import Combine
import Foundation

/// Persists which context packs are on (and any the user adds), and resolves
/// the ones active for the app being dictated into. Built-ins start enabled and
/// app-scoped, so the software pack quietly kicks in in VS Code and the design
/// pack in Figma, with no dilution elsewhere — the user can disable any, mark
/// some "always on", or add their own in Settings.
final class ContextPackStore: ObservableObject, @unchecked Sendable {
    static let shared = ContextPackStore()

    private let key = "context_packs_v1"
    @Published private(set) var packs: [ContextPack]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode([ContextPack].self, from: data) {
            packs = Self.merging(saved: saved, catalog: ContextPackCatalog.builtIn)
        } else {
            packs = ContextPackCatalog.builtIn
        }
    }

    private let defaults: UserDefaults

    /// What the user sees after an upgrade. A built-in pack's contents (name,
    /// terms, aliases, triggers) always come from the catalog, so vocabulary
    /// shipped in a later release reaches people who had already toggled
    /// something; only their `enabled` / `alwaysOn` choices are carried over.
    /// Built-ins appear in catalog order — packs shipped since included, and
    /// ones since retired dropped — followed by the user's own packs exactly
    /// as saved.
    static func merging(saved: [ContextPack], catalog: [ContextPack]) -> [ContextPack] {
        let catalogIDs = Set(catalog.map(\.id))
        var savedByID: [String: ContextPack] = [:]
        for pack in saved where savedByID[pack.id] == nil { savedByID[pack.id] = pack }

        let builtIns = catalog.map { shipped -> ContextPack in
            guard let mine = savedByID[shipped.id] else { return shipped }
            var pack = shipped
            pack.enabled = mine.enabled
            pack.alwaysOn = mine.alwaysOn
            return pack
        }
        let own = saved.filter { !$0.isBuiltIn && !catalogIDs.contains($0.id) }
        return builtIns + own
    }

    var enabledPacks: [ContextPack] { packs.filter(\.enabled) }

    /// Packs active for a given app/URL (pure resolver; this is the impure entry).
    func resolved(forApp bundleID: String?, url: String? = nil) -> [ContextPack] {
        PackResolver.packs(forApp: bundleID, url: url, enabledPacks: enabledPacks)
    }

    func setEnabled(_ enabled: Bool, for id: String) { update(id) { $0.enabled = enabled } }
    func setAlwaysOn(_ alwaysOn: Bool, for id: String) { update(id) { $0.alwaysOn = alwaysOn } }

    func addCustomPack(name: String, terms: [String]) {
        let pack = ContextPack(id: "user-" + UUID().uuidString, name: name, terms: terms,
                               enabled: true, alwaysOn: true, isBuiltIn: false)
        packs.append(pack)
        persist()
    }

    func remove(id: String) {
        packs.removeAll { $0.id == id && !$0.isBuiltIn }
        persist()
    }

    /// Replaces a pack's term list (used by the custom-pack editor).
    func setTerms(_ terms: [String], for id: String) { update(id) { $0.terms = terms } }

    private func update(_ id: String, _ change: (inout ContextPack) -> Void) {
        guard let index = packs.firstIndex(where: { $0.id == id }) else { return }
        change(&packs[index])
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(packs) { defaults.set(data, forKey: key) }
    }
}
