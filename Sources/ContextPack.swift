import Foundation

// Context packs: switchable domain vocabularies that make dictation (and
// meetings) get the right spelling of jargon everywhere, not just in a meeting.
// Like Wispr Flow's packs, but auto-selected by the app you're dictating into —
// the software pack kicks in in VS Code/Terminal, design in Figma, etc. Enabled
// packs' terms bias the recognizer AND feed the phonetic/fuzzy corrector, so
// "cache"/"Kubernetes"/"Freshdesk" come out right.
//
// No reference tool ships domain packs (they use one flat user list); this
// grafts VoiceInk's app/URL trigger-bundling (GPL — design only, reimplemented)
// onto Megaphone's existing biasing + correction. Packs STACK (a Figma tab in
// Chrome can load design + your always-on packs); the whole selection is pure
// and unit-tested.

struct ContextPack: Codable, Identifiable, Equatable, Sendable {
    /// A known mishearing that is itself made of real words, so no fuzzy
    /// matcher can (or should) touch it: in a terminal "cloud code" is
    /// "Claude Code". Applied as an exact, whole-word replacement only while
    /// the pack is active. `heard` must be something nobody dictating in the
    /// pack's apps means literally — see the catalog safety test.
    struct Alias: Codable, Equatable, Sendable {
        var heard: String
        var written: String
    }

    var id: String
    var name: String
    var terms: [String]
    /// Heard -> written phrases for mishearings spelled unlike the term.
    var aliases: [Alias] = []
    /// Frontmost-app bundle IDs that activate this pack.
    var appBundleIDs: [String] = []
    /// Host (or host/path, or "*.host") patterns that activate it in a browser.
    var urlPatterns: [String] = []
    /// Master on/off. A disabled pack never applies.
    var enabled: Bool = true
    /// Apply regardless of which app is focused (a "global" pack the user opts
    /// into), not only when an app/URL matches.
    var alwaysOn: Bool = false
    var isBuiltIn: Bool = true
}

extension ContextPack {
    private enum CodingKeys: String, CodingKey {
        case id, name, terms, aliases, appBundleIDs, urlPatterns, enabled, alwaysOn, isBuiltIn
    }

    /// Every field after `terms` is optional on disk, so packs saved by an
    /// earlier release (which had no `aliases`) keep decoding instead of
    /// silently resetting the user's choices to the defaults.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        terms = try container.decode([String].self, forKey: .terms)
        aliases = try container.decodeIfPresent([Alias].self, forKey: .aliases) ?? []
        appBundleIDs = try container.decodeIfPresent([String].self, forKey: .appBundleIDs) ?? []
        urlPatterns = try container.decodeIfPresent([String].self, forKey: .urlPatterns) ?? []
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        alwaysOn = try container.decodeIfPresent(Bool.self, forKey: .alwaysOn) ?? false
        isBuiltIn = try container.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? true
    }
}

enum PackResolver {
    /// The packs active for the given app/URL, in priority order (URL matches,
    /// then app matches, then always-on), de-duplicated by id. Pure: no
    /// NSWorkspace, no I/O.
    static func packs(forApp bundleID: String?, url: String?, enabledPacks: [ContextPack]) -> [ContextPack] {
        let on = enabledPacks.filter(\.enabled)
        let byURL = url.map { u in on.filter { pack in pack.urlPatterns.contains { urlMatches($0, u) } } } ?? []
        let byApp = bundleID.map { b in on.filter { $0.appBundleIDs.contains(b) } } ?? []
        let global = on.filter(\.alwaysOn)
        var seen = Set<String>()
        var out: [ContextPack] = []
        for pack in byURL + byApp + global where seen.insert(pack.id).inserted { out.append(pack) }
        return out
    }

    /// Host-or-subdomain match with an optional path-segment prefix, and a
    /// leading "*." wildcard. "figma.com" matches figma.com and
    /// www.figma.com; "*.atlassian.net" matches any subdomain;
    /// "salesforce.com/lightning" matches that path prefix.
    static func urlMatches(_ pattern: String, _ url: String) -> Bool {
        let normalizedURL = url.contains("://") ? url : "https://" + url
        guard let components = URLComponents(string: normalizedURL), var host = components.host?.lowercased() else { return false }
        if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
        let path = components.path.lowercased()

        let patternParts = pattern.lowercased().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        var patternHost = String(patternParts[0])
        let hostOK: Bool
        if patternHost.hasPrefix("*.") {
            let suffix = String(patternHost.dropFirst(1))   // ".atlassian.net"
            hostOK = host.hasSuffix(suffix)
        } else {
            if patternHost.hasPrefix("www.") { patternHost = String(patternHost.dropFirst(4)) }
            hostOK = host == patternHost || host.hasSuffix("." + patternHost)
        }
        guard hostOK else { return false }
        if patternParts.count == 2, !patternParts[1].isEmpty {
            let wanted = "/" + patternParts[1].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return path.hasPrefix(wanted)
        }
        return true
    }

    /// Merges the user's own dictionary terms (highest priority) with the active
    /// packs' terms, de-duplicated case-insensitively and capped. Dictionary
    /// first so a user's own names beat generic jargon when the cap bites.
    static func mergedTerms(dictionary: [String], packs: [ContextPack], limit: Int) -> [String] {
        merged([dictionary, packs.flatMap(\.terms)], limit: limit)
    }

    /// The recogniser's hint list: the user's own terms, then the packs for
    /// this app, then words the app learned by itself. When the cap bites
    /// the user's terms are never dropped; a quarter of the remaining room is
    /// kept for learned words so large packs cannot starve them, and the
    /// packs take the rest.
    static func biasingTerms(manual: [String], packs: [ContextPack], learned: [String], limit: Int) -> [String] {
        let packTerms = packs.flatMap(\.terms)
        let own = merged([manual], limit: limit)
        let room = limit - own.count
        guard room > 0 else { return own }
        let learnedShare = Swift.min(learned.count, room / 4)
        let withPacks = merged([own, packTerms], limit: limit - learnedShare)
        return merged([withPacks, learned, packTerms], limit: limit)
    }

    /// The active packs' aliases as exact corrections, for
    /// `TranscriptTidier.apply(corrections:to:)`. The first pack to claim a
    /// heard phrase wins, and a phrase the user wrote their own Exact
    /// Correction for is left to that rule — even one that keeps the words
    /// as they are, which is how someone opts out of an alias.
    static func aliasCorrections(
        packs: [ContextPack],
        userCorrections: [TranscriptTidier.CorrectionMapping]
    ) -> [TranscriptTidier.CorrectionMapping] {
        var seen = Set(userCorrections.map { aliasKey($0.spoken) })
        var out: [TranscriptTidier.CorrectionMapping] = []
        for alias in packs.flatMap(\.aliases) {
            let heard = alias.heard.trimmingCharacters(in: .whitespacesAndNewlines)
            let written = alias.written.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !heard.isEmpty, !written.isEmpty, seen.insert(aliasKey(heard)).inserted else { continue }
            out.append(TranscriptTidier.CorrectionMapping(spoken: heard, replacement: written))
        }
        return out
    }

    /// Case-, accent- and spacing-insensitive identity of a heard phrase,
    /// matching how `TranscriptTidier.apply` compares them.
    private static func aliasKey(_ phrase: String) -> String {
        phrase.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func merged(_ groups: [[String]], limit: Int) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for term in groups.joined() {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 256 else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                out.append(trimmed)
                if out.count == limit { break }
            }
        }
        return out
    }
}

/// The built-in packs. Seeded with common domain terms; the user can disable
/// any, mark some always-on, or add their own in Settings.
enum ContextPackCatalog {
    static let builtIn: [ContextPack] = [
        ContextPack(id: "software", name: "Software & Engineering", terms: [
            "cache", "Kubernetes", "Docker", "Postgres", "Redis", "nginx", "Kafka", "GraphQL",
            "OAuth", "JWT", "SDK", "CLI", "Terraform", "Grafana", "Prometheus", "TypeScript",
            "Rust", "Golang", "async", "mutex", "regex", "localhost", "webhook", "middleware",
            "idempotent", "latency", "throughput", "gRPC", "DynamoDB", "stdout", "stderr", "API",
        ], appBundleIDs: [
            "com.microsoft.VSCode", "com.apple.dt.Xcode", "com.googlecode.iterm2", "com.apple.Terminal",
            "dev.warp.Warp-Stable", "com.mitchellh.ghostty", "dev.zed.Zed",
            "com.todesktop.230313mzl4w4u92", "com.jetbrains.intellij", "com.jetbrains.pycharm",
            "com.sublimetext.4", "com.github.atom", "com.apple.dt.Xcode",
        ]),
        ContextPack(id: "ai", name: "AI & ML", terms: [
            "Hugging Face", "DeepSeek", "Sarvam", "Qwen", "Llama", "Mistral", "Gemma", "LoRA",
            "fine-tuning", "fine-tune", "embeddings", "tokenizer", "quantization", "inference",
            "dataset", "benchmark", "eval", "evals", "RLHF", "distillation", "Claude", "GPT",
            "Gemini", "abliterated", "checkpoint", "prompt", "GPU", "CUDA", "PyTorch", "Claude Code",
        ], aliases: [
            ContextPack.Alias(heard: "cloud code", written: "Claude Code"),
            ContextPack.Alias(heard: "clawed code", written: "Claude Code"),
        ], appBundleIDs: [
            "com.microsoft.VSCode", "com.apple.Terminal", "com.googlecode.iterm2",
            "com.todesktop.230313mzl4w4u92", "dev.warp.Warp-Stable",
        ], urlPatterns: ["huggingface.co", "colab.research.google.com", "wandb.ai"]),
        ContextPack(id: "product", name: "Product & PM", terms: [
            "roadmap", "backlog", "sprint", "standup", "OKR", "KPI", "MVP", "churn", "cohort",
            "funnel", "retention", "North Star", "PRD", "epic", "Jira", "Confluence", "Figma",
            "stakeholder", "GTM", "DAU", "MAU", "NPS", "Kanban", "retro", "velocity", "burndown",
        ], urlPatterns: ["*.atlassian.net", "linear.app", "notion.so"]),
        ContextPack(id: "design", name: "Design", terms: [
            "Figma", "Sketch", "kerning", "leading", "tracking", "baseline", "bezier", "vector",
            "raster", "SVG", "RGBA", "gradient", "affordance", "wireframe", "mockup", "prototype",
            "Auto Layout", "component", "variant", "typography", "serif", "viewport", "breakpoint",
            "palette", "opacity", "artboard", "Tailwind",
        ], appBundleIDs: ["com.figma.Desktop", "com.bohemiancoding.sketch3"], urlPatterns: ["figma.com"]),
        ContextPack(id: "finance", name: "Finance", terms: [
            "EBITDA", "amortization", "accrual", "equity", "liquidity", "derivative", "hedge",
            "arbitrage", "dividend", "portfolio", "yield", "basis points", "APR", "APY", "cap table",
            "ARR", "MRR", "runway", "burn rate", "valuation", "IPO", "ledger", "reconciliation",
            "GAAP", "collateral", "leverage",
        ], appBundleIDs: ["com.microsoft.Excel", "com.apple.iWork.Numbers"]),
        ContextPack(id: "medical", name: "Medical", terms: [
            "hypertension", "myocardial infarction", "tachycardia", "bradycardia", "dyspnea", "sepsis",
            "anticoagulant", "metformin", "ibuprofen", "acetaminophen", "MRI", "ECG", "EKG", "PRN",
            "dosage", "milligram", "diagnosis", "prognosis", "etiology", "comorbidity", "intravenous",
            "subcutaneous", "prophylaxis", "triage", "oncology", "cardiology", "nephrology",
        ]),
        ContextPack(id: "legal", name: "Legal", terms: [
            "plaintiff", "defendant", "deposition", "subpoena", "affidavit", "tort", "indemnification",
            "arbitration", "jurisdiction", "injunction", "liability", "covenant", "estoppel",
            "voir dire", "habeas corpus", "discovery", "litigation", "counterclaim", "statute",
            "pursuant", "hereinafter", "force majeure", "due diligence", "fiduciary", "escrow",
        ]),
        ContextPack(id: "sales", name: "Sales", terms: [
            "pipeline", "prospect", "MQL", "SQL", "SDR", "quota", "upsell", "cross-sell", "renewal",
            "onboarding", "discovery call", "CRM", "Salesforce", "HubSpot", "Freshdesk", "outbound",
            "inbound", "close rate", "ACV", "ARR", "forecast", "objection", "procurement", "Zendesk",
        ], urlPatterns: ["*.salesforce.com", "*.hubspot.com", "*.freshdesk.com"]),
        ContextPack(id: "academia", name: "Academia & Research", terms: [
            "hypothesis", "methodology", "p-value", "regression", "corpus", "peer review", "citation",
            "bibliography", "dissertation", "empirical", "qualitative", "quantitative", "longitudinal",
            "meta-analysis", "ANOVA", "heuristic", "epistemology", "pedagogy", "rubric", "syllabus",
            "preprint", "arXiv", "DOI", "et al.", "confound",
        ]),
    ]
}
