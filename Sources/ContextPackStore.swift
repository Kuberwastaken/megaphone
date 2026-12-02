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
            // Keep the user's saved state, and add any built-in packs shipped
            // since (by id) so upgrades gain new packs without losing settings.
            var merged = saved
            let have = Set(saved.map(\.id))
            for pack in ContextPackCatalog.builtIn where !have.contains(pack.id) { merged.append(pack) }
            packs = merged
        } else {
            packs = ContextPackCatalog.builtIn
        }
    }

    private let defaults: UserDefaults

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
