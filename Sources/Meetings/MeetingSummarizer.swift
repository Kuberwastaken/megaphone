import Foundation
import FoundationModels
import os

private let meetingSummaryLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "MeetingSummarizer")

/// What the summarizer knows about a meeting besides its transcript.
struct MeetingContextInfo: Sendable {
    var title: String
    var attendees: [String]
    var app: String?
    var template: MeetingTemplate = .standard
    var duration: TimeInterval = 0

    /// Apple's model over-writes; aim the notes at a length that suits the
    /// meeting (a Yogurt finding).
    var targetWords: Int {
        switch duration {
        case ..<(15 * 60): return 150
        case ..<(45 * 60): return 250
        case ..<(75 * 60): return 350
        default: return 450
        }
    }
}

/// Writes meeting notes with Apple's on-device model.
///
/// The model reads about 4k tokens at once, so notes are built while the
/// meeting streams in: every few minutes the newest transcript chunk is folded
/// into a compact `MeetingRollingState`. Each call sees only that state plus
/// one chunk, so meeting length never matters, and the final pass after the
/// call only combines the digest with the user's own notes — it finishes in
/// seconds. Structured output uses runtime `DynamicGenerationSchema`s (the
/// `@Generable` macro needs Xcode's macro plugin, which plain swiftc lacks).
actor MeetingSummarizer {
    static let shared = MeetingSummarizer()

    private let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)

    enum Failure: LocalizedError {
        case unavailable(String)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .unavailable(let reason): return "Apple Intelligence is unavailable (\(reason))."
            case .timedOut: return "The on-device model took too long."
            }
        }
    }

    var isAvailable: Bool {
        if case .available = model.availability { return true }
        return false
    }

    // MARK: Budgeting

    /// Tokens left for one transcript chunk once the instructions, the current
    /// digest, prompt scaffolding, and room for the reply are accounted for.
    func chunkBudget(for state: MeetingRollingState) async -> Int {
        let instructionTokens = await tokens(Self.rollingInstructions)
        let stateTokens = await tokens(state.promptText)
        let fixed = instructionTokens + stateTokens + 200
        let replyReserve = 1_100
        return max(300, min(1_600, model.contextSize - fixed - replyReserve))
    }

    func tokens(_ text: String) async -> Int {
        if #available(macOS 26.4, *), let exact = try? await model.tokenCount(for: text) {
            return exact
        }
        return MeetingTokenEstimate.conservative(text)
    }

    // MARK: Rolling notes

    /// Folds one transcript chunk into the digest and returns the new digest.
    func fold(_ chunk: MeetingChunker.Chunk, into state: MeetingRollingState, context: MeetingContextInfo) async throws -> MeetingRollingState {
        try ensureAvailable()
        let prompt = """
        MEETING: \(context.title)\(context.attendees.isEmpty ? "" : "\nATTENDEES: " + context.attendees.joined(separator: ", "))

        CURRENT NOTES:
        \(state.promptText)

        NEW TRANSCRIPT \(MeetingTranscript.timestamp(chunk.segments.first?.start ?? 0))–\(MeetingTranscript.timestamp(chunk.endTime)):
        \(chunk.text)

        Return the complete updated notes.
        """
        let session = LanguageModelSession(model: model, tools: [], instructions: Self.rollingInstructions)
        let content = try await respond(session, prompt: prompt, schema: Self.rollingSchema, maxTokens: 1_000)

        var next = MeetingRollingState()
        let fallbackStart = chunk.segments.first?.start ?? state.coveredUntil
        for topic in (try? content.value([GeneratedContent].self, forProperty: "topics")) ?? [] {
            guard let title = try? topic.value(String.self, forProperty: "title") else { continue }
            let points = (try? topic.value([String].self, forProperty: "points")) ?? []
            let stamp = (try? topic.value(String.self, forProperty: "startedAt")) ?? ""
            let previousStart = state.topics.first(where: { $0.title == title })?.startSeconds
            let start: TimeInterval = Self.seconds(fromTimestamp: stamp) ?? previousStart ?? fallbackStart
            next.topics.append(MeetingTopic(title: title, points: MeetingNotesCleanup.dedupedStrings(points), startSeconds: start))
        }
        next.decisions = MeetingNotesCleanup.dedupedStrings((try? content.value([String].self, forProperty: "decisions")) ?? [])
        // An owner must be someone the meeting actually mentions.
        let known = state.actionItems.compactMap(\.owner) + context.attendees + ["You"]
        next.actionItems = MeetingNotesCleanup.dedupedActionItems(
            MeetingNotesCleanup.groundedOwners(Self.actionItems(from: content), transcript: chunk.text, knownNames: known)
        )
        next.openQuestions = MeetingNotesCleanup.dedupedStrings((try? content.value([String].self, forProperty: "openQuestions")) ?? [])
        next.coveredUntil = chunk.endTime

        // A reply that dropped everything is a model failure, not a meeting
        // with nothing in it: keep what we had and just advance the cursor.
        if next.isEmpty && !state.isEmpty {
            var kept = state
            kept.coveredUntil = chunk.endTime
            return kept
        }
        return next
    }

    // MARK: Final notes

    /// Turns the digest and the user's own notes into finished meeting notes.
    func finalNotes(state: MeetingRollingState, userNotes: String, context: MeetingContextInfo) async throws -> MeetingNotes {
        try ensureAvailable()
        // The user's notes are the outline; keep them within budget so the
        // digest always fits beside them.
        var notes = userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        while await tokens(notes) > 700, notes.count > 200 {
            notes = String(notes.prefix(Int(Double(notes.count) * 0.8)))
        }
        let prompt = """
        MEETING: \(context.title)\(context.app.map { "\nAPP: \($0)" } ?? "")\(context.attendees.isEmpty ? "" : "\nATTENDEES: " + context.attendees.joined(separator: ", "))

        MY NOTES:
        \(notes.isEmpty ? "(none)" : notes)

        MEETING DIGEST:
        \(state.promptText)

        \(context.template.sections.isEmpty
            ? "Choose the sections yourself."
            : "Use exactly these sections, in this order: " + context.template.sections.joined(separator: "; ") + ". Leave out a section the meeting did not cover.")
        Aim for about \(context.targetWords) words in total.
        """
        let session = LanguageModelSession(model: model, tools: [], instructions: Self.finalInstructions)
        let content = try await respond(session, prompt: prompt, schema: Self.notesSchema, maxTokens: 1_300)

        let sections: [MeetingNotesSection] = ((try? content.value([GeneratedContent].self, forProperty: "sections")) ?? [])
            .compactMap { section in
                guard let heading = try? section.value(String.self, forProperty: "heading") else { return nil }
                let bullets = MeetingNotesCleanup.dedupedStrings(
                    (try? section.value([String].self, forProperty: "bullets")) ?? []
                ).filter { $0.lowercased() != heading.lowercased() }
                return bullets.isEmpty || MeetingNotesCleanup.isListHeading(heading)
                    ? nil
                    : MeetingNotesSection(heading: heading, bullets: bullets)
            }
        let title = ((try? content.value(String.self, forProperty: "title")) ?? context.title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Decisions, action items and open questions are copied from the
        // digest rather than regenerated, so the last pass can't invent or
        // duplicate them.
        return MeetingNotes(
            title: title.isEmpty ? context.title : title,
            summary: ((try? content.value(String.self, forProperty: "summary")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            sections: sections,
            decisions: MeetingNotesCleanup.dedupedStrings(state.decisions),
            actionItems: MeetingNotesCleanup.dedupedActionItems(state.actionItems),
            followUps: MeetingNotesCleanup.dedupedStrings(state.openQuestions)
        )
    }

    // MARK: Model plumbing

    private func ensureAvailable() throws {
        if case .unavailable(let reason) = model.availability {
            throw Failure.unavailable(String(describing: reason))
        }
    }

    private func respond(_ session: LanguageModelSession, prompt: String, schema: GenerationSchema, maxTokens: Int) async throws -> GeneratedContent {
        let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: maxTokens)
        return try await withThrowingTaskGroup(of: GeneratedContent?.self) { group in
            group.addTask {
                try await session.respond(to: prompt, schema: schema, includeSchemaInPrompt: true, options: options).content
            }
            group.addTask {
                try await Task.sleep(for: .seconds(45))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let content = first else {
                os_log(.error, log: meetingSummaryLog, "meeting summarization timed out")
                throw Failure.timedOut
            }
            return content
        }
    }

    private static func actionItems(from content: GeneratedContent) -> [MeetingActionItem] {
        ((try? content.value([GeneratedContent].self, forProperty: "actionItems")) ?? []).compactMap { item in
            guard let task = try? item.value(String.self, forProperty: "task"),
                  !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let owner = (try? item.value(String.self, forProperty: "owner"))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let unknown = ["", "unknown", "none", "n/a", "unassigned"]
            return MeetingActionItem(task: task, owner: owner.flatMap { unknown.contains($0.lowercased()) ? nil : $0 })
        }
    }

    static func seconds(fromTimestamp stamp: String) -> TimeInterval? {
        let parts = stamp.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(separator: ":").compactMap { Int($0) }
        guard (2...3).contains(parts.count) else { return nil }
        return TimeInterval(parts.reduce(0) { $0 * 60 + $1 })
    }

    // MARK: Prompts and schemas

    static let rollingInstructions = """
    You keep running notes for a meeting while it happens. You get the notes so far and the newest part of the transcript. \
    Return the complete updated notes: keep everything from the current notes that still matters, merge in what is new, \
    and merge duplicates. Never invent facts. "You" is the person taking these notes and "Them" is everyone else on the call; \
    use real names only when the transcript gives them. \
    Topics: one per distinct subject, a short title, the transcript time it started (mm:ss), and up to six short factual points. \
    Decisions: only what the group explicitly agreed to. An idea someone liked but postponed ("let's not decide today") is an \
    open question, not a decision. Action items: only tasks someone committed to or was asked to do, with an owner only when \
    the transcript names one; never add generic tasks, and drop tasks the transcript says are already done. \
    Open questions: things raised but not resolved. Every list may be empty; only include real items. Stay compact.
    """

    static let finalInstructions = """
    You write the final notes for a meeting from two inputs: MY NOTES, written by the person who was in the meeting, and a \
    MEETING DIGEST built from the transcript. MY NOTES show what matters to them: cover every point in them, expanded with \
    details from the digest, and keep their wording for names, numbers, and terms. Then add anything else important from the \
    digest. Be factual and concise and never invent anything. \
    Title: what the meeting was about, at most eight words, without the app name or date. Summary: one to three sentences. \
    Sections: two to six themed sections of short bullet points about what was discussed, merging related digest topics; \
    decisions and action items are listed separately, so do not repeat them as bullets.
    """

    private static let actionItemSchema = DynamicGenerationSchema(
        name: "ActionItem",
        properties: [
            .init(name: "task", description: "The concrete task", schema: DynamicGenerationSchema(type: String.self)),
            .init(name: "owner", description: "Who owns it, only if stated", schema: DynamicGenerationSchema(type: String.self), isOptional: true),
        ]
    )

    private static let topicSchema = DynamicGenerationSchema(
        name: "Topic",
        properties: [
            .init(name: "title", description: "Short topic title", schema: DynamicGenerationSchema(type: String.self)),
            .init(name: "startedAt", description: "Transcript time the topic started, mm:ss", schema: DynamicGenerationSchema(type: String.self)),
            .init(name: "points", schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: 6)),
        ]
    )

    private static func list(_ name: String, _ description: String, max: Int) -> DynamicGenerationSchema.Property {
        .init(name: name, description: description,
              schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: max))
    }

    static let rollingSchema: GenerationSchema = {
        let root = DynamicGenerationSchema(
            name: "MeetingDigest",
            properties: [
                .init(name: "topics", schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(referenceTo: "Topic"), maximumElements: 12)),
                list("decisions", "Explicit decisions", max: 8),
                .init(name: "actionItems", schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(referenceTo: "ActionItem"), maximumElements: 10)),
                list("openQuestions", "Unresolved questions", max: 6),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [topicSchema, actionItemSchema])
    }()

    static let notesSchema: GenerationSchema = {
        let section = DynamicGenerationSchema(
            name: "Section",
            properties: [
                .init(name: "heading", schema: DynamicGenerationSchema(type: String.self)),
                .init(name: "bullets", schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: 8)),
            ]
        )
        let root = DynamicGenerationSchema(
            name: "MeetingNotes",
            properties: [
                .init(name: "title", description: "Specific title, at most eight words", schema: DynamicGenerationSchema(type: String.self)),
                .init(name: "summary", description: "One to three sentences", schema: DynamicGenerationSchema(type: String.self)),
                .init(name: "sections", schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(referenceTo: "Section"), maximumElements: 6)),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [section])
    }()
}
