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
    /// packs take the rest. Stacked packs take turns, so each gets its
    /// leading (most-misheard) terms in instead of the first pack filling
    /// every slot.
    static func biasingTerms(manual: [String], packs: [ContextPack], learned: [String], limit: Int) -> [String] {
        let packTerms = interleaved(packs.map(\.terms))
        let own = merged([manual], limit: limit)
        let room = limit - own.count
        guard room > 0 else { return own }
        let learnedShare = Swift.min(learned.count, room / 4)
        let withPacks = merged([own, packTerms], limit: limit - learnedShare)
        return merged([withPacks, learned, packTerms], limit: limit)
    }

    /// One from each list in turn: [a1, b1, a2, b2, a3, ...].
    private static func interleaved(_ lists: [[String]]) -> [String] {
        var out: [String] = []
        let longest = lists.map(\.count).max() ?? 0
        for index in 0..<longest {
            for list in lists where index < list.count { out.append(list[index]) }
        }
        return out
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

/// The built-in packs. The user can disable any, mark some always-on, or add
/// their own in Settings; a built-in pack's contents always come from here,
/// so vocabulary added in an update reaches everyone.
///
/// What belongs in a pack: words a recogniser plausibly gets wrong or
/// mis-cases — product names, acronyms, jargon compounds — not everyday
/// words it already writes correctly. Order matters: packs stack and the
/// recogniser's hint list is capped, so each pack leads with the terms most
/// often misheard. Every term is also a replacement target for
/// `TermCorrector`, which joins exact splits on its own ("git hub" ->
/// "GitHub"); that is why compounds of everyday phrases ("open code",
/// "home brew", "roll back", "lake house") are left out. Aliases are only for mishearings
/// spelled unlike the term, and must pass the safety test in
/// ContextPackTests.
enum ContextPackCatalog {
    /// Code editors and IDEs.
    private static let editors = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium",
        "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf", "dev.zed.Zed", "com.apple.dt.Xcode",
        "com.google.android.studio", "com.jetbrains.intellij", "com.jetbrains.intellij.ce",
        "com.jetbrains.pycharm", "com.jetbrains.pycharm.ce", "com.jetbrains.WebStorm", "com.jetbrains.goland",
        "com.sublimetext.4", "com.panic.Nova", "com.github.atom",
    ]

    /// Terminal emulators.
    private static let terminals = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
    ]

    private typealias Alias = ContextPack.Alias

    static let builtIn: [ContextPack] = [
        ContextPack(id: "software", name: "Software & Engineering", terms: [
            "Kubernetes", "kubectl", "nginx", "PostgreSQL", "Postgres", "MySQL", "SQLite", "Redis",
            "GraphQL", "gRPC", "OAuth", "JWT", "JSON", "YAML", "TOML", "regex", "localhost", "stdout",
            "stderr", "stdin", "sudo", "chmod", "grep", "tmux", "zsh", "SSH", "npm", "pnpm",
            "GitHub", "GitLab", "Bitbucket", "Docker", "Terraform", "Kafka", "RabbitMQ",
            "Elasticsearch", "MongoDB", "DynamoDB", "Supabase", "Firebase", "Vercel", "Netlify",
            "TypeScript", "JavaScript", "Golang", "Kotlin", "SwiftUI", "Rust", "Elixir", "Haskell",
            "Scala", "C#", "C++", "Objective-C", "WebAssembly", "Wasm", "React", "Next.js", "Node.js",
            "Vue", "Svelte", "SvelteKit", "Angular", "Django", "Flask", "FastAPI", "Ruby on Rails",
            "Laravel", "Spring Boot", "Vite", "webpack", "Deno", "Tailwind", "pytest", "ESLint",
            "Xcode", "VS Code", "Neovim", "IntelliJ", "PyCharm", "cache", "async", "mutex", "webhook",
            "middleware", "idempotent", "latency", "throughput", "monorepo", "codebase", "refactor",
            "linter", "namespace", "enum", "struct", "boolean", "nullable", "UUID", "CORS",
            "WebSocket", "REST API", "SDK", "CLI", "API", "dotenv", "cron", "Unicode", "UTF-8",
            "Grafana", "Prometheus",
        ], aliases: [
            Alias(heard: "kube control", written: "kubectl"),
            Alias(heard: "cube control", written: "kubectl"),
            Alias(heard: "kube cuttle", written: "kubectl"),
            Alias(heard: "cube cuttle", written: "kubectl"),
            Alias(heard: "engine x", written: "nginx"),
            Alias(heard: "postgres sequel", written: "PostgreSQL"),
            Alias(heard: "sequel lite", written: "SQLite"),
            Alias(heard: "sequel light", written: "SQLite"),
            Alias(heard: "oh auth", written: "OAuth"),
            Alias(heard: "tee mux", written: "tmux"),
            Alias(heard: "pie test", written: "pytest"),
            Alias(heard: "pie charm", written: "PyCharm"),
            Alias(heard: "c sharp", written: "C#"),
            Alias(heard: "c plus plus", written: "C++"),
        ], appBundleIDs: editors + terminals + ["com.github.GitHubClient"],
        urlPatterns: ["github.com", "gitlab.com", "stackoverflow.com"]),
        ContextPack(id: "ai", name: "AI & ML", terms: [
            "Claude Code", "Claude", "Claude Opus", "Claude Sonnet", "Claude Haiku", "Anthropic",
            "OpenAI", "ChatGPT", "GPT", "Codex", "Gemini", "Gemini CLI", "Gemma", "DeepMind",
            "DeepSeek", "Qwen", "Llama", "Mistral", "Mixtral", "Grok", "Groq", "xAI", "Kimi", "GLM",
            "Sarvam", "Hugging Face", "Ollama", "LM Studio", "llama.cpp", "vLLM", "MLX", "Unsloth",
            "GGUF", "safetensors", "PyTorch", "TensorFlow", "JAX", "Keras", "CUDA", "GPU", "TPU",
            "Nvidia", "H100", "GitHub Copilot", "Copilot", "Windsurf", "Aider", "Cline", "Replit",
            "Perplexity", "Midjourney", "Stable Diffusion", "Sora", "LangChain", "LangGraph",
            "LlamaIndex", "DSPy", "MCP", "RAG", "LLM", "agentic", "subagent", "system prompt",
            "context window", "prompt", "tokenizer", "embeddings", "vector database", "transformer",
            "fine-tuning", "fine-tune", "LoRA", "QLoRA", "RLHF", "DPO", "SFT", "GRPO", "PPO",
            "distillation", "quantization", "inference", "checkpoint", "hyperparameter", "epoch",
            "softmax", "logits", "backpropagation", "gradient descent", "overfitting",
            "mixture of experts", "MoE", "multimodal", "hallucination", "chain of thought",
            "few-shot", "zero-shot", "eval", "evals", "benchmark", "MMLU", "SWE-bench", "dataset",
            "abliterated", "Kaggle", "Colab", "Jupyter", "wandb",
        ], aliases: [
            Alias(heard: "cloud code", written: "Claude Code"),
            Alias(heard: "clawed code", written: "Claude Code"),
            Alias(heard: "cloud opus", written: "Claude Opus"),
            Alias(heard: "cloud sonnet", written: "Claude Sonnet"),
            Alias(heard: "cloud haiku", written: "Claude Haiku"),
            Alias(heard: "pie torch", written: "PyTorch"),
            Alias(heard: "pi torch", written: "PyTorch"),
            Alias(heard: "oh llama", written: "Ollama"),
            Alias(heard: "g g u f", written: "GGUF"),
        ], appBundleIDs: [
            "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",
            "com.exafunction.windsurf", "dev.zed.Zed",
        ] + terminals, urlPatterns: [
            "huggingface.co", "colab.research.google.com", "wandb.ai", "aistudio.google.com", "platform.openai.com", "console.anthropic.com",
            "kaggle.com", "openrouter.ai", "replicate.com",
        ]),
        ContextPack(id: "devops", name: "DevOps & Cloud", terms: [
            "AWS", "EC2", "S3", "AWS Lambda", "ECS", "EKS", "Fargate", "CloudFront", "CloudWatch",
            "CloudFormation", "CloudTrail", "Route 53", "IAM", "VPC", "RDS", "DynamoDB", "SQS", "SNS",
            "API Gateway", "Azure", "GCP", "Google Cloud", "Cloud Run", "GKE", "Kubernetes", "kubectl",
            "k8s", "Helm", "Kustomize", "Docker", "Docker Compose", "Dockerfile", "Podman",
            "containerd", "Terraform", "Pulumi", "Ansible", "Argo CD", "GitHub Actions", "GitLab CI",
            "Jenkins", "CircleCI", "Buildkite", "CI/CD", "Istio", "Envoy", "Linkerd", "Datadog",
            "Grafana", "Prometheus", "Loki", "Jaeger", "OpenTelemetry", "Sentry", "PagerDuty",
            "New Relic", "Splunk", "Kibana", "Elasticsearch", "observability", "SLO", "SLA", "SLI",
            "MTTR", "postmortem", "runbook", "Cloudflare", "Vercel", "Netlify", "Heroku",
            "Fly.io", "DigitalOcean", "Hetzner", "Tailscale", "WireGuard", "nginx", "HAProxy",
            "HashiCorp", "etcd", "systemd", "crontab", "SSH", "TLS", "SSL", "DNS", "CDN", "CIDR",
            "IPv4", "IPv6", "load balancer", "autoscaling", "ingress", "egress", "canary deploy",
            "blue-green deployment", "LaunchDarkly", "feature flag", "YAML", "uptime",
        ], aliases: [
            Alias(heard: "kube control", written: "kubectl"),
            Alias(heard: "cube control", written: "kubectl"),
            Alias(heard: "kube cuttle", written: "kubectl"),
            Alias(heard: "cube cuttle", written: "kubectl"),
            Alias(heard: "engine x", written: "nginx"),
            Alias(heard: "k eight s", written: "k8s"),
            Alias(heard: "h a proxy", written: "HAProxy"),
        ], appBundleIDs: ["com.docker.docker"], urlPatterns: [
            "console.aws.amazon.com", "portal.azure.com", "console.cloud.google.com", "dash.cloudflare.com",
            "datadoghq.com", "grafana.net", "vercel.com", "app.netlify.com", "pagerduty.com", "sentry.io",
            "app.terraform.io", "dashboard.heroku.com", "cloud.digitalocean.com",
        ]),
        ContextPack(id: "data", name: "Data & Analytics", terms: [
            "Snowflake", "BigQuery", "Redshift", "Databricks", "dbt", "Airflow", "Dagster", "Fivetran",
            "Airbyte", "Looker", "Looker Studio", "Tableau", "Power BI", "Metabase", "Jupyter",
            "Jupyter Notebook", "pandas", "NumPy", "SciPy", "scikit-learn", "Polars", "DuckDB",
            "ClickHouse", "Spark", "PySpark", "Hadoop", "Presto", "Trino", "Parquet", "Avro",
            "Delta Lake", "Apache Iceberg", "Kafka", "Postgres", "SQL", "NoSQL", "ETL", "ELT", "OLAP",
            "OLTP", "data warehouse", "data lake", "data mart", "star schema", "fact table",
            "dimension table", "CTE", "window function", "VLOOKUP", "XLOOKUP", "pivot table",
            "Google Sheets", "CSV", "dataframe", "dataset", "schema", "upsert", "deduplication",
            "cardinality", "granularity", "p-value", "confidence interval", "standard deviation",
            "percentile", "p95", "p99", "linear regression", "logistic regression", "correlation",
            "statistical significance", "null hypothesis", "chi-squared", "t-test", "ANOVA", "Bayesian",
            "Monte Carlo", "time series", "seasonality", "imputation", "normalization", "heatmap",
            "scatter plot", "box plot", "matplotlib", "seaborn", "Plotly", "ggplot2", "RStudio",
            "Streamlit", "Mixpanel", "Amplitude", "cohort", "A/B test", "KPI", "DAU", "MAU",
            "feature engineering",
        ], aliases: [
            Alias(heard: "jupiter notebook", written: "Jupyter Notebook"),
            Alias(heard: "num pie", written: "NumPy"),
            Alias(heard: "sci pie", written: "SciPy"),
            Alias(heard: "sigh pie", written: "SciPy"),
            Alias(heard: "pie spark", written: "PySpark"),
            Alias(heard: "psychic learn", written: "scikit-learn"),
            Alias(heard: "v look up", written: "VLOOKUP"),
            Alias(heard: "x look up", written: "XLOOKUP"),
            Alias(heard: "kai squared", written: "chi-squared"),
        ], appBundleIDs: [
            "com.tinyapp.TablePlus", "com.jetbrains.datagrip", "org.jkiss.dbeaver.core.product",
        ], urlPatterns: [
            "snowflakecomputing.com", "app.snowflake.com", "console.cloud.google.com/bigquery",
            "cloud.databricks.com", "lookerstudio.google.com", "looker.com", "online.tableau.com",
            "public.tableau.com", "app.powerbi.com", "mixpanel.com", "amplitude.com",
            "docs.google.com/spreadsheets",
        ]),
        ContextPack(id: "product", name: "Product & PM", terms: [
            "roadmap", "backlog", "sprint", "standup", "OKR", "KPI", "MVP", "churn", "cohort",
            "funnel", "retention", "North Star", "PRD", "epic", "Jira", "Confluence", "Figma",
            "stakeholder", "GTM", "DAU", "MAU", "NPS", "Kanban", "retro", "velocity", "burndown",
        ], urlPatterns: ["*.atlassian.net", "linear.app", "notion.so"]),
        ContextPack(id: "marketing", name: "Marketing & Growth", terms: [
            "SEO", "SEM", "SERP", "CAC", "LTV", "CLV", "ROAS", "ROI", "CTR", "CPC", "CPM", "CPA", "CPL",
            "CRO", "AOV", "ARPU", "GMV", "MQL", "ICP", "PLG", "GTM", "UGC", "CTA", "UTM", "NPS", "KPI",
            "MoM", "YoY", "QoQ", "TOFU", "MOFU", "BOFU", "A/B test", "A/B testing", "multivariate",
            "attribution", "multi-touch attribution", "last-click attribution", "incrementality",
            "lookalike audience", "retargeting", "remarketing", "lifecycle marketing", "drip campaign",
            "click-through rate", "conversion rate", "bounce rate", "deliverability", "DKIM", "DMARC",
            "SPF", "backlinks", "long-tail keywords", "keyword research", "meta description",
            "alt text", "schema markup", "sitemap", "Core Web Vitals", "E-E-A-T", "paid social",
            "product-led growth", "HubSpot", "Marketo", "Mailchimp", "Klaviyo", "Braze", "Iterable",
            "Customer.io", "Mixpanel", "Google Analytics", "GA4", "Google Ads", "Google Tag Manager",
            "Search Console", "Looker Studio", "Meta Ads", "Meta Pixel", "LinkedIn Ads", "TikTok Ads",
            "Semrush", "Ahrefs", "Moz", "Hotjar", "Optimizely", "Unbounce", "Webflow", "WordPress",
            "Hootsuite", "Sprout Social", "Intercom", "ZoomInfo", "G2", "Capterra", "Product Hunt",
        ], aliases: [
            Alias(heard: "g a four", written: "GA4"),
            Alias(heard: "ga four", written: "GA4"),
            Alias(heard: "e e a t", written: "E-E-A-T"),
        ], urlPatterns: [
            "ads.google.com", "analytics.google.com", "tagmanager.google.com",
            "search.google.com/search-console", "lookerstudio.google.com", "business.facebook.com",
            "adsmanager.facebook.com", "hubspot.com", "mailchimp.com", "klaviyo.com", "semrush.com",
            "ahrefs.com", "webflow.com", "linkedin.com/campaignmanager", "ads.tiktok.com",
        ]),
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
        ], appBundleIDs: ["org.zotero.zotero"], urlPatterns: [
            "arxiv.org", "scholar.google.com", "overleaf.com", "semanticscholar.org",
        ]),
    ]
}
