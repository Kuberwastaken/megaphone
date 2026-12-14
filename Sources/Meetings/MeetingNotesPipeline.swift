import Foundation

// Meeting notes as map → store → reduce:
//
// 1. Map: the transcript is cut into ~3-minute windows at speaker turns, and
//    each window is summarised ON ITS OWN into a small record (key points,
//    decisions, tasks, open questions). Records are stored on the meeting and
//    never re-emitted, so nothing plateaus or gets overwritten.
// 2. Never lose a window: a failed or invalid window is retried smaller and
//    stricter; if it still fails it is stored as failed and retried when the
//    call ends. Every transcript line belongs to some stored window.
// 3. Reduce: after the call — once speaker labels and corrections are in —
//    changed or failed windows are summarised again, and the records are
//    merged (hierarchically when they don't fit the model) into final notes.
// 4. Ground: every line is checked against the transcript it came from and
//    dropped when unsupported; timestamps and speakers come from the
//    supporting line, never from the model.
//
// The model sits behind small protocols, so all of this is pure and tested.

/// What one window's model call returns, before grounding.
struct MeetingWindowDraft: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        var topic: String
        var speaker: String?
        var text: String
    }

    struct Item: Equatable, Sendable {
        var text: String
        /// The decider for a decision, the owner for a task.
        var speaker: String?
    }

    var points: [Point] = []
    var decisions: [Item] = []
    var tasks: [Item] = []
    var questions: [Item] = []

    var lineCount: Int { points.count + decisions.count + tasks.count + questions.count }
}

extension MeetingWindowDraft {
    /// Reads the plain-text form of a window reply — one item per line, the
    /// kind first and fields separated by vertical bars — used when the model
    /// declines structured output for a stretch it would happily summarise in
    /// plain text. Speakers and owners outside the given labels are dropped
    /// (owner becomes unassigned), list sizes are capped like the schema's,
    /// and anything that isn't an item line is ignored.
    static func parse(
        _ reply: String,
        speakers: [String],
        owners: [String],
        maxPoints: Int = 5,
        maxDecisions: Int = 3,
        maxTasks: Int = 3,
        maxQuestions: Int = 2
    ) -> MeetingWindowDraft {
        func match(_ value: String, in labels: [String]) -> String? {
            labels.first { $0.caseInsensitiveCompare(value) == .orderedSame }
        }
        var draft = MeetingWindowDraft()
        for raw in reply.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            line = line.replacingOccurrences(of: #"^([-•]|\d+[.)])\s*"#, with: "", options: .regularExpression)
            // "KIND | a | b", "KIND: a | b", or "**KIND**, a, b".
            guard let kindRange = line.range(of: #"^\**(POINT|DECISION|TASK|QUESTION)\**\s*[:|,]\s*"#,
                                             options: [.regularExpression, .caseInsensitive]) else { continue }
            let kind = line[kindRange].filter(\.isLetter).uppercased()
            let rest = String(line[kindRange.upperBound...])
            let separator = rest.contains("|") ? "|" : ","
            var fields = rest.components(separatedBy: separator)
                .map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*"))) }
            // With commas the note itself may contain commas: the label
            // and topic come first, everything after is the text. A leading
            // field is a label only if it names one (or says unassigned),
            // except in the bar format, where its slot is fixed.
            func leadingLabel(_ labels: [String], fixedSlot: Bool) -> String? {
                guard fields.count >= 2 else { return nil }
                if let label = match(fields[0], in: labels) {
                    fields.removeFirst()
                    return label
                }
                if fixedSlot || ["unassigned", "none", "unknown", "nobody"].contains(fields[0].lowercased()) {
                    fields.removeFirst()
                }
                return nil
            }
            func text() -> String {
                fields.joined(separator: separator == "|" ? " " : ", ").trimmingCharacters(in: .whitespaces)
            }
            switch kind {
            case "POINT" where draft.points.count < maxPoints:
                let speaker = leadingLabel(speakers, fixedSlot: separator == "|" && fields.count >= 3)
                let topic = fields.count >= 2 ? fields.removeFirst() : ""
                let note = text()
                if !note.isEmpty { draft.points.append(Point(topic: topic, speaker: speaker, text: note)) }
            case "TASK" where draft.tasks.count < maxTasks:
                let owner = leadingLabel(owners, fixedSlot: separator == "|")
                let task = text()
                if !task.isEmpty { draft.tasks.append(Item(text: task, speaker: owner)) }
            case "DECISION" where draft.decisions.count < maxDecisions:
                _ = leadingLabel(speakers, fixedSlot: false)
                let decision = text()
                if !decision.isEmpty { draft.decisions.append(Item(text: decision, speaker: nil)) }
            case "QUESTION" where draft.questions.count < maxQuestions:
                _ = leadingLabel(speakers, fixedSlot: false)
                let question = text()
                if !question.isEmpty { draft.questions.append(Item(text: question, speaker: nil)) }
            default:
                continue
            }
        }
        return draft
    }
}

/// Everything one window's model call needs.
struct MeetingWindowRequest: Equatable, Sendable {
    var transcript: String
    var start: TimeInterval
    var end: TimeInterval
    /// Speaker labels exactly as they appear in this window.
    var speakers: [String]
    /// Who may own a task: this window's speakers, plus attendees the window
    /// mentions by name.
    var owners: [String]
    /// Recent topic titles, so a continuing discussion keeps its title.
    var earlierTopics: [String]
    /// Set on a retry: fewer, more literal items.
    var strict: Bool
}

protocol MeetingWindowMapping: Sendable {
    func mapWindow(_ request: MeetingWindowRequest) async throws -> MeetingWindowDraft
}

/// The model calls of the reduce step.
protocol MeetingNotesReducing: Sendable {
    /// Merges the key points of consecutive windows into at most `maxPoints`.
    func condense(_ digest: String, speakers: [String], maxPoints: Int) async throws -> [MeetingWindowDraft.Point]
    /// Writes the prose parts of the final notes; each element is the draft so far.
    func streamFinal(digest: String, userNotes: String, context: MeetingContextInfo) async throws
        -> AsyncThrowingStream<MeetingNotesPipeline.FinalDraft, Error>
}

/// What the final pass knows about a meeting besides its key points.
struct MeetingContextInfo: Sendable {
    var title: String
    var attendees: [String]
    /// Kept for callers; never shown to the model, which would otherwise
    /// treat the call app or browser as a topic or a team.
    var app: String?
    var template: MeetingTemplate = .standard
    var duration: TimeInterval = 0

    /// Apple's on-device model writes long; aim the notes at a length that
    /// suits the meeting.
    var targetWords: Int {
        switch duration {
        case ..<(15 * 60): return 150
        case ..<(45 * 60): return 250
        case ..<(75 * 60): return 350
        default: return 450
        }
    }
}

/// The meeting facts the pipeline needs besides its transcript.
struct MeetingNotesContext: Sendable {
    var attendees: [String] = []
    /// The other person's name in a 1:1, used instead of "Them".
    var remoteName: String?
    var sourceApp: String?

    init(attendees: [String] = [], remoteName: String? = nil, sourceApp: String? = nil) {
        self.attendees = attendees
        self.remoteName = remoteName
        self.sourceApp = sourceApp
    }

    init(record: MeetingRecord) {
        self.init(attendees: record.attendees, remoteName: record.remoteSpeakerName, sourceApp: record.sourceApp)
    }

    /// The label the model sees and every note carries.
    func label(_ segment: MeetingSegment) -> String {
        if let label = segment.speakerLabel, !label.isEmpty { return label }
        return segment.speaker == .me ? "You" : (remoteName ?? "Them")
    }

    var attendeeNames: [String] {
        attendees.map(MeetingPerson.shortName).filter { !$0.isEmpty && !$0.contains("@") }
    }
}

enum MeetingNotesPipeline {
    /// A window with fewer words than this is small talk or a sign-off; it
    /// is stored as summarised-with-nothing instead of costing a model call.
    static let minimumWords = 12
    /// A window is summarised again at the end when this share of its words
    /// changed (corrections, late lines).
    static let materialChange = 0.2
    /// While live, the newest lines are held back this long because the two
    /// tracks finalize at slightly different times.
    static let liveHoldBack: TimeInterval = 10

    // MARK: Map

    /// Transcript lines not yet in any stored window, echo-free and in time
    /// order. While live (`elapsed` set) the newest few seconds are held back.
    static func pendingSegments(_ record: MeetingRecord, elapsed: TimeInterval?) -> [MeetingSegment] {
        let cursor = coveredUntil(record.noteWindows)
        // Echo removal only pairs a mic line with call audio playing within a
        // second of it, so the summarised past can be skipped without
        // changing the result.
        let recent = record.segments.filter { $0.end >= cursor - 3 }
        return MeetingTranscript.removingEchoes(recent)
            .filter { $0.start > cursor || (record.noteWindows.isEmpty && $0.start >= cursor) }
            .filter { elapsed == nil || $0.end < elapsed! - liveHoldBack }
            .sorted { $0.start < $1.start }
    }

    static func coveredUntil(_ windows: [MeetingWindowNotes]) -> TimeInterval {
        windows.map(\.end).max() ?? 0
    }

    /// Summarises one window. A failure is retried with the stricter prompt
    /// on each half, and a half that fails again on each of its halves: the
    /// model's refusals and misreads usually come from one short stretch, so
    /// smaller windows recover the rest. Always returns records that together
    /// cover every line of `window`; ones that still failed are marked
    /// `.failed` for a retry when the call ends.
    static func summarize(
        _ window: MeetingWindowPlanner.Window,
        context: MeetingNotesContext,
        earlierTopics: [String],
        mapper: MeetingWindowMapping,
        previousAttempts: Int = 0
    ) async -> [MeetingWindowNotes] {
        await summarize(window, context: context, earlierTopics: earlierTopics, mapper: mapper,
                        attempts: previousAttempts + 1, strict: false, splitsLeft: 2)
    }

    private static func summarize(
        _ window: MeetingWindowPlanner.Window,
        context: MeetingNotesContext,
        earlierTopics: [String],
        mapper: MeetingWindowMapping,
        attempts: Int,
        strict: Bool,
        splitsLeft: Int
    ) async -> [MeetingWindowNotes] {
        let notes = await attempt(window, context: context, earlierTopics: earlierTopics, strict: strict,
                                  mapper: mapper, attempts: attempts)
        if notes.state == .mapped { return [notes] }
        guard splitsLeft > 0 else { return [notes] }
        guard let (left, right) = MeetingWindowPlanner.halves(window, label: context.label) else {
            // One line: a last, stricter try in place.
            return strict ? [notes] : [await attempt(window, context: context, earlierTopics: earlierTopics, strict: true,
                                                     mapper: mapper, attempts: attempts + 1)]
        }
        let leftNotes = await summarize(left, context: context, earlierTopics: earlierTopics, mapper: mapper,
                                        attempts: attempts + 1, strict: true, splitsLeft: splitsLeft - 1)
        let rightTopics = earlierTopics + leftNotes.flatMap { $0.points.compactMap(\.topic) }
        let rightNotes = await summarize(right, context: context, earlierTopics: rightTopics, mapper: mapper,
                                         attempts: attempts + 1, strict: true, splitsLeft: splitsLeft - 1)
        return leftNotes + rightNotes
    }

    private static func attempt(
        _ window: MeetingWindowPlanner.Window,
        context: MeetingNotesContext,
        earlierTopics: [String],
        strict: Bool,
        mapper: MeetingWindowMapping,
        attempts: Int
    ) async -> MeetingWindowNotes {
        let source = MeetingWindowPlanner.render(window.segments, label: context.label)
        let failed = MeetingWindowNotes(start: window.start, end: window.end, state: .failed, attempts: attempts, sourceText: source)
        let wordCount = window.segments.reduce(0) { $0 + $1.text.split(separator: " ").count }
        guard wordCount >= minimumWords else {
            return MeetingWindowNotes(start: window.start, end: window.end, state: .mapped, attempts: attempts - 1, sourceText: source)
        }
        let request = self.request(for: window, source: source, context: context, earlierTopics: earlierTopics, strict: strict)
        guard let draft = try? await mapper.mapWindow(request) else { return failed }
        // Nothing at all from a long stretch of speech is a misread too; a
        // strict retry on a smaller window is believed when it is empty.
        if draft.lineCount == 0, !strict, wordCount >= 120 { return failed }
        let notes = grounded(draft, window: failed, request: request, context: context)
        // A reply whose every line is unsupported is a misread window, not a
        // window with nothing in it.
        if draft.lineCount >= 2, notes.points.isEmpty, notes.decisions.isEmpty, notes.tasks.isEmpty, notes.questions.isEmpty {
            return failed
        }
        return notes
    }

    static func request(
        for window: MeetingWindowPlanner.Window,
        source: String,
        context: MeetingNotesContext,
        earlierTopics: [String],
        strict: Bool
    ) -> MeetingWindowRequest {
        var speakers: [String] = []
        for segment in window.segments where !speakers.contains(context.label(segment)) {
            speakers.append(context.label(segment))
        }
        let lower = source.lowercased()
        let named = context.attendeeNames.filter { name in
            !speakers.contains(name) && MeetingNoteRules.containsWord(lower, name.lowercased())
        }
        var topics: [String] = []
        for topic in earlierTopics.reversed() where !topics.contains(where: { $0.caseInsensitiveCompare(topic) == .orderedSame }) {
            topics.insert(topic, at: 0)
            if topics.count == 6 { break }
        }
        return MeetingWindowRequest(transcript: source, start: window.start, end: window.end, speakers: speakers,
                                    owners: speakers + named, earlierTopics: topics, strict: strict)
    }

    /// Turns a model draft into a stored record, keeping only lines the
    /// window's transcript supports. Timestamps come from the supporting
    /// line; speakers must be labels the window actually contains.
    static func grounded(
        _ draft: MeetingWindowDraft,
        window: MeetingWindowNotes,
        request: MeetingWindowRequest,
        context: MeetingNotesContext
    ) -> MeetingWindowNotes {
        let lines = MeetingGrounding.parse(window.sourceText)
        let allowedNames = request.owners
        var notes = window
        notes.state = .mapped

        func check(_ text: String, speaker: String?) -> (support: MeetingGrounding.Support, line: MeetingGrounding.Line)? {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            let support = MeetingGrounding.support(cleaned, in: lines, preferring: speaker)
            guard support.isSupported, let index = support.bestLine,
                  MeetingGrounding.unsupportedNames(cleaned, in: lines, allowed: allowedNames).isEmpty,
                  MeetingNoteRules.unspokenAppNames(in: cleaned, lines: lines, sourceApp: context.sourceApp).isEmpty else { return nil }
            return (support, lines[index])
        }
        /// The supporting line and its neighbours, for cue checks.
        func neighbourhood(_ line: MeetingGrounding.Line) -> [MeetingGrounding.Line] {
            guard let index = lines.firstIndex(of: line) else { return [line] }
            return Array(lines[max(0, index - 1)...min(lines.count - 1, index + 1)])
        }

        var lastTopic: String?
        let spoken = Set(lines.flatMap { MeetingGrounding.contentWords($0.text) })
        notes.points = draft.points.compactMap { point in
            let text = MeetingNotesCleanup.cleanedBullet(point.text)
            guard MeetingNoteRules.isNotePoint(text), let (_, line) = check(text, speaker: point.speaker) else { return nil }
            var topic = point.topic.trimmingCharacters(in: .whitespacesAndNewlines)
            // A topic is a title, so it is only checked for app names and
            // for naming something the window actually talks about.
            let topicWords = MeetingGrounding.contentWords(topic)
            if topic.isEmpty || MeetingNotesCleanup.isGenericItem(topic)
                || !topicWords.contains(where: { word in spoken.contains { MeetingGrounding.sameWord(word, $0) } })
                || !MeetingNoteRules.unspokenAppNames(in: topic, lines: lines, sourceApp: context.sourceApp).isEmpty {
                topic = lastTopic ?? ""
            }
            lastTopic = topic.isEmpty ? lastTopic : topic
            // Credit the person whose line it is: the model's label when that
            // speaker has a supporting line, otherwise the best line's speaker.
            let speaker = speakerFor(text, modelSpeaker: point.speaker, bestLine: line, lines: lines, speakers: request.speakers)
            return MeetingNoteLine(text: text, speaker: speaker, seconds: line.seconds, topic: topic.isEmpty ? nil : topic)
        }
        // The model sometimes repeats itself; keep the first of near-duplicates.
        let uniqueTexts = Set(MeetingNotesCleanup.dedupedStrings(notes.points.map(\.text)))
        var seenTexts = Set<String>()
        notes.points = notes.points.filter { uniqueTexts.contains($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) && seenTexts.insert($0.text).inserted }
        let points = notes.points

        var tasks: [MeetingNoteLine] = []
        for task in draft.tasks {
            let item = MeetingNotesCleanup.normalizedActionItem(MeetingActionItem(task: task.text, owner: nil))
            guard let (_, line) = check(item.task, speaker: task.speaker),
                  MeetingNoteRules.isTask(support: [line]) else { continue }
            let owner = MeetingNoteRules.owner(modelOwner: task.speaker, supportLine: line,
                                               speakers: request.speakers, allowed: request.owners)
            tasks.append(MeetingNoteLine(text: item.task, speaker: owner, seconds: line.seconds))
        }
        let kept = MeetingNotesCleanup.dedupedActionItems(tasks.map { MeetingActionItem(task: $0.text, owner: $0.speaker) })
        notes.tasks = kept.map { item in
            let words = MeetingNotesCleanup.significantWords(item.task)
            let source = tasks.first { $0.text == item.task }
                ?? tasks.max { MeetingNotesCleanup.similarity(MeetingNotesCleanup.significantWords($0.text), words)
                    < MeetingNotesCleanup.similarity(MeetingNotesCleanup.significantWords($1.text), words) }
            return MeetingNoteLine(text: item.task, speaker: item.owner, seconds: source?.seconds ?? window.start)
        }

        let taskTexts = notes.tasks.map(\.text)
        let decisionTexts = MeetingNotesCleanup.decisions(draft.decisions.map(\.text), excludingTasks: taskTexts)
        notes.decisions = draft.decisions.compactMap { decision in
            guard decisionTexts.contains(decision.text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let (_, line) = check(decision.text, speaker: decision.speaker),
                  MeetingNoteRules.isDecision(decision.text, support: neighbourhood(line)) else { return nil }
            return MeetingNoteLine(text: decision.text.trimmingCharacters(in: .whitespacesAndNewlines), speaker: line.speaker, seconds: line.seconds)
        }

        let questionTexts = MeetingNotesCleanup.meaningful(draft.questions.map(\.text))
        notes.questions = draft.questions.compactMap { question in
            let text = question.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard questionTexts.contains(text), let (_, line) = check(text, speaker: nil),
                  MeetingNoteRules.isOpenQuestion(text, support: [line]) else { return nil }
            return MeetingNoteLine(text: text, speaker: line.speaker, seconds: line.seconds)
        }
        notes.points = points
        return notes
    }

    private static func speakerFor(
        _ text: String,
        modelSpeaker: String?,
        bestLine: MeetingGrounding.Line,
        lines: [MeetingGrounding.Line],
        speakers: [String]
    ) -> String {
        guard let modelSpeaker, speakers.contains(modelSpeaker) else { return bestLine.speaker }
        if bestLine.speaker == modelSpeaker { return modelSpeaker }
        let own = lines.filter { $0.speaker == modelSpeaker }
        let ownSupport = MeetingGrounding.support(text, in: own)
        let bestSupport = MeetingGrounding.support(text, in: [bestLine])
        return ownSupport.matched >= max(2, bestSupport.matched - 1) ? modelSpeaker : bestLine.speaker
    }

    /// The last few topic titles, newest last.
    static func earlierTopics(_ windows: [MeetingWindowNotes], limit: Int = 6) -> [String] {
        var topics: [String] = []
        for topic in windows.flatMap({ $0.points.compactMap(\.topic) }).reversed()
        where !topics.contains(where: { $0.caseInsensitiveCompare(topic) == .orderedSame }) {
            topics.insert(topic, at: 0)
            if topics.count == limit { break }
        }
        return topics
    }

    // MARK: Completing the windows after the call

    /// Brings the stored windows up to date with the final transcript (after
    /// speaker labelling and corrections): summarises the tail, summarises
    /// again any window that failed or whose words changed materially, and
    /// relabels the rest without a model call.
    static func complete(
        _ record: MeetingRecord,
        budgetTokens: Int,
        mapper: MeetingWindowMapping
    ) async -> [MeetingWindowNotes] {
        let context = MeetingNotesContext(record: record)
        let label = context.label
        let windows = record.noteWindows.sorted { $0.start < $1.start }
        let segments = MeetingTranscript.removingEchoes(record.segments)
        let (perWindow, tail) = MeetingWindowPlanner.membership(windows: windows.map { ($0.start, $0.end) }, segments: segments)
        var result: [MeetingWindowNotes] = []

        for (index, window) in windows.enumerated() {
            let current = perWindow[index]
            guard !current.isEmpty else { continue }
            let text = MeetingWindowPlanner.render(current, label: label)
            if window.state == .failed || MeetingWindowPlanner.changeRatio(old: window.sourceText, new: text) > materialChange {
                for next in MeetingWindowPlanner.windows(current, budgetTokens: budgetTokens, label: label) {
                    result += await summarize(next, context: context, earlierTopics: earlierTopics(result), mapper: mapper,
                                              previousAttempts: window.attempts)
                }
            } else {
                result.append(relabelled(window, newText: text, segments: current, context: context))
            }
        }

        for next in MeetingWindowPlanner.windows(tail, budgetTokens: budgetTokens, label: label) {
            result += await summarize(next, context: context, earlierTopics: earlierTopics(result), mapper: mapper)
        }
        return result
    }

    /// Moves a window's lines onto the final speaker labels without a model
    /// call. A line credited to label L at time t goes to whoever now speaks
    /// the first line at or after t that L spoke before; e.g. "Them" becomes
    /// "Speaker 2" once speaker detection has split the remote side.
    static func relabelled(
        _ window: MeetingWindowNotes,
        newText: String,
        segments: [MeetingSegment],
        context: MeetingNotesContext
    ) -> MeetingWindowNotes {
        let oldLines = MeetingGrounding.parse(window.sourceText)
        func newLabel(_ old: String?, at seconds: TimeInterval) -> String? {
            guard let old else { return nil }
            guard let match = oldLines.first(where: { $0.seconds >= seconds.rounded(.down) && $0.speaker == old })
                    ?? oldLines.last(where: { $0.speaker == old }) else { return old }
            let track: MeetingSpeaker = old == "You" ? .me : .them
            let candidates = segments.filter { $0.start.rounded(.down) == match.seconds }
            let segment = candidates.first { $0.speaker == track } ?? candidates.first
            return segment.map(context.label) ?? old
        }
        func moved(_ line: MeetingNoteLine) -> MeetingNoteLine {
            var line = line
            let replacement = newLabel(line.speaker, at: line.seconds)
            if let old = line.speaker, let replacement, replacement != old, old == "Them" {
                line.text = MeetingNoteText.replacingLabel(old, with: replacement, in: line.text)
            }
            line.speaker = replacement
            return line
        }
        var updated = window
        updated.points = window.points.map(moved)
        updated.decisions = window.decisions.map(moved)
        updated.tasks = window.tasks.map(moved)
        updated.questions = window.questions.map(moved)
        updated.sourceText = newText
        return updated
    }

    // MARK: Live notes

    /// The live notes shown during the call, derived from the stored
    /// windows: key points grouped by topic (in order of first mention), and
    /// every decision, task and open question so far.
    static func rollingState(from windows: [MeetingWindowNotes]) -> MeetingRollingState {
        var state = MeetingRollingState()
        let ordered = windows.sorted { $0.start < $1.start }
        for point in ordered.flatMap(\.points) {
            let title = point.topic ?? "Discussion"
            let bullet = point.speaker.map { speaker in
                MeetingNoteRules.containsWord(point.text, speaker) ? point.text : "\(speaker): \(point.text)"
            } ?? point.text
            if let index = state.topics.firstIndex(where: { sameTopic($0.title, title) }) {
                state.topics[index].points.append(bullet)
            } else {
                state.topics.append(MeetingTopic(title: title, points: [bullet], startSeconds: point.seconds))
            }
        }
        let tasks = MeetingNotesCleanup.dedupedActionItems(ordered.flatMap(\.tasks).map { MeetingActionItem(task: $0.text, owner: $0.speaker) })
        state.actionItems = tasks
        state.decisions = MeetingNotesCleanup.decisions(ordered.flatMap(\.decisions).map(\.text), excludingTasks: tasks.map(\.task))
        state.openQuestions = MeetingNotesCleanup.dedupedStrings(ordered.flatMap(\.questions).map(\.text))
        state.coveredUntil = coveredUntil(windows)
        return state
    }

    static func sameTopic(_ lhs: String, _ rhs: String) -> Bool {
        if lhs.caseInsensitiveCompare(rhs) == .orderedSame { return true }
        let a = MeetingNotesCleanup.significantWords(lhs), b = MeetingNotesCleanup.significantWords(rhs)
        return !a.isEmpty && !b.isEmpty && MeetingNotesCleanup.similarity(a, b) >= 0.67 && min(a.count, b.count) >= 2
    }

    /// A reader-facing note when some of the call couldn't be summarised.
    static func issue(for windows: [MeetingWindowNotes]) -> String? {
        let failed = windows.filter { $0.state == .failed }
        guard !failed.isEmpty else { return nil }
        let stretches = failed.map { "\(MeetingTranscript.timestamp($0.start))–\(MeetingTranscript.timestamp($0.end))" }
        return "Notes are incomplete: the on-device model couldn't summarise "
            + (failed.count == 1 ? "one part of the call (\(stretches[0]))" : "\(failed.count) parts of the call (\(stretches.joined(separator: ", ")))")
            + ". Its transcript is saved; choose Regenerate Notes to try again."
    }

    // MARK: Reduce

    /// A run of consecutive windows' key points, as the final pass reads them.
    struct DigestBlock: Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval
        var points: [MeetingNoteLine]

        var text: String {
            points.map { point in
                "- [\(MeetingTranscript.timestamp(point.seconds))] "
                    + (point.topic.map { "\($0) — " } ?? "")
                    + (point.speaker.map { "\($0): " } ?? "")
                    + point.text
            }.joined(separator: "\n")
        }
    }

    static func digestBlocks(_ windows: [MeetingWindowNotes]) -> [DigestBlock] {
        windows.sorted { $0.start < $1.start }
            .filter { !$0.points.isEmpty }
            .map { DigestBlock(start: $0.start, end: $0.end, points: $0.points) }
    }

    /// Groups consecutive blocks into batches that each fit `budgetTokens`.
    /// A block too big on its own gets a batch of its own.
    static func batches(_ blocks: [DigestBlock], budgetTokens: Int, estimate: (String) -> Int = MeetingTokenEstimate.conservative) -> [[DigestBlock]] {
        var result: [[DigestBlock]] = []
        var current: [DigestBlock] = []
        var tokens = 0
        for block in blocks {
            let cost = estimate(block.text) + 12
            if !current.isEmpty, tokens + cost > budgetTokens {
                result.append(current)
                current = []
                tokens = 0
            }
            current.append(block)
            tokens += cost
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Shrinks the digest until it fits one model call: consecutive blocks
    /// are batched to fit, each batch is condensed into one block, and that
    /// repeats. Coverage stays even because every stretch of the call is
    /// condensed separately with the same share of space. A condense that
    /// fails or doesn't shrink falls back to keeping every other point, so
    /// this always finishes.
    static func reduce(
        _ blocks: [DigestBlock],
        budgetTokens: Int,
        estimate: @escaping (String) -> Int = MeetingTokenEstimate.conservative,
        condense: ([DigestBlock]) async -> DigestBlock?
    ) async -> [DigestBlock] {
        func cost(_ blocks: [DigestBlock]) -> Int {
            estimate(blocks.map(\.text).joined(separator: "\n")) + 12 * blocks.count
        }
        var blocks = blocks
        var round = 0
        while cost(blocks) > budgetTokens, round < 8 {
            round += 1
            let before = cost(blocks)
            var next: [DigestBlock] = []
            for group in batches(blocks, budgetTokens: budgetTokens, estimate: estimate) {
                let points = group.reduce(0) { $0 + $1.points.count }
                if round <= 4, let merged = await condense(group), !merged.points.isEmpty, merged.points.count < points {
                    next.append(merged)
                } else {
                    next.append(thinned(group))
                }
            }
            // Nothing left to shrink (one point per stretch): stop rather
            // than loop; the final pass trims its own input.
            if cost(next) >= before { break }
            blocks = next
        }
        return blocks
    }

    /// Keeps every other point of a batch, spread evenly over its stretch.
    static func thinned(_ group: [DigestBlock]) -> DigestBlock {
        let points = group.flatMap(\.points).enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
        return DigestBlock(start: group.first?.start ?? 0, end: group.last?.end ?? 0, points: points)
    }

    // MARK: Final notes

    /// What the final model call writes: the prose parts of the notes.
    struct FinalDraft: Equatable, Sendable {
        var title: String
        var summary: String
        var sections: [MeetingNotesSection]

        /// Reads the plain-text form of the final notes ("TITLE:", "SUMMARY:",
        /// "## heading", "- bullet"), the fallback when the model declines
        /// structured output.
        static func parse(_ reply: String) -> FinalDraft {
            var draft = FinalDraft(title: "", summary: "", sections: [])
            for raw in reply.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.uppercased().hasPrefix("TITLE:") {
                    draft.title = line.dropFirst(6).trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*\"")))
                } else if line.uppercased().hasPrefix("SUMMARY:") {
                    draft.summary = line.dropFirst(8).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("#") {
                    let heading = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*")))
                    if !heading.isEmpty { draft.sections.append(MeetingNotesSection(heading: heading, bullets: [])) }
                } else if let marker = line.first, "-*•".contains(marker), !draft.sections.isEmpty {
                    let bullet = line.dropFirst().trimmingCharacters(in: .whitespaces)
                    if !bullet.isEmpty { draft.sections[draft.sections.count - 1].bullets.append(bullet) }
                }
            }
            return draft
        }
    }

    /// The digest the final pass reads: key points in time order, one block
    /// per part of the meeting, so every part is in front of the model.
    static func digestText(_ blocks: [DigestBlock]) -> String {
        blocks.enumerated().map { index, block in
            "PART \(index + 1) (\(MeetingTranscript.timestamp(block.start))–\(MeetingTranscript.timestamp(block.end)))\n" + block.text
        }.joined(separator: "\n\n")
    }

    /// Condenses a batch of blocks with the model, then grounds the merged
    /// points against the batch's windows so their speakers and timestamps
    /// still come from the transcript.
    static func condensed(
        _ group: [DigestBlock],
        windows: [MeetingWindowNotes],
        reducer: MeetingNotesReducing,
        context: MeetingNotesContext,
        maxPoints: Int
    ) async -> DigestBlock? {
        guard let start = group.first?.start, let end = group.last?.end else { return nil }
        let covered = windows.filter { $0.start >= start && $0.end <= end }
        let lines = covered.flatMap { MeetingGrounding.parse($0.sourceText) }
        var speakers: [String] = []
        for line in lines where !speakers.contains(line.speaker) { speakers.append(line.speaker) }
        guard !speakers.isEmpty,
              let merged = try? await reducer.condense(group.map(\.text).joined(separator: "\n"), speakers: speakers, maxPoints: maxPoints)
        else { return nil }
        let source = MeetingWindowNotes(start: start, end: end, state: .mapped, attempts: 1,
                                        sourceText: covered.map(\.sourceText).joined(separator: "\n"))
        let request = MeetingWindowRequest(transcript: source.sourceText, start: start, end: end, speakers: speakers,
                                           owners: speakers, earlierTopics: [], strict: false)
        let points = grounded(MeetingWindowDraft(points: merged), window: source, request: request, context: context).points
        return DigestBlock(start: start, end: end, points: points.sorted { $0.seconds < $1.seconds })
    }

    /// The whole after-call pass: completes the windows against the final
    /// transcript, reduces their records, and writes the final notes. A
    /// failed final pass still leaves notes built from the records, and a
    /// stretch that couldn't be summarised is reported, never silently lost.
    static func buildNotes(
        _ record: MeetingRecord,
        mapper: MeetingWindowMapping,
        reducer: MeetingNotesReducing,
        windowBudget: Int,
        digestBudget: Int,
        onPartial: ((MeetingNotes) -> Void)? = nil
    ) async -> MeetingRecord {
        var record = record
        let notesContext = MeetingNotesContext(record: record)
        record.noteWindows = await complete(record, budgetTokens: windowBudget, mapper: mapper)
        record.rollingState = rollingState(from: record.noteWindows)
        record.notesIssue = issue(for: record.noteWindows)

        let hasPoints = record.noteWindows.contains { !$0.points.isEmpty }
        let userNotes = record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasPoints || !userNotes.isEmpty || !record.rollingState.isEmpty else {
            let failed = record.noteWindows.contains { $0.state == .failed }
            record.notes = nil
            record.status = failed ? .transcriptOnly : .ready
            if record.notesIssue == nil, !record.segments.isEmpty {
                record.notesIssue = "Nothing in this call stood out enough for notes; the transcript is saved."
            }
            return record
        }

        let blocks = await reduce(digestBlocks(record.noteWindows), budgetTokens: digestBudget) { group in
            let points = group.reduce(0) { $0 + $1.points.count }
            return await condensed(group, windows: record.noteWindows, reducer: reducer, context: notesContext,
                                   maxPoints: max(2, points / 2))
        }
        let context = MeetingContextInfo(title: record.title, attendees: record.attendees, app: record.sourceApp,
                                         template: record.template, duration: record.duration)
        var latest: FinalDraft?
        do {
            for try await draft in try await reducer.streamFinal(digest: digestText(blocks), userNotes: userNotes, context: context) {
                latest = draft
                onPartial?(notes(from: draft, windows: record.noteWindows, fallbackTitle: record.title,
                                 context: notesContext, grounding: false))
            }
        } catch {
            latest = nil
        }
        if let latest {
            record.notes = notes(from: latest, windows: record.noteWindows, fallbackTitle: record.title, context: notesContext)
        } else {
            record.notes = fallbackNotes(windows: record.noteWindows, title: record.title)
            record.notesIssue = (record.notesIssue.map { $0 + " " } ?? "")
                + "The summary couldn't be written, so these are the notes taken during the call."
        }
        record.status = .ready
        return record
    }

    /// Final notes from the model's prose plus the stored window records.
    /// Decisions, action items and follow-ups come straight from the records
    /// (already grounded), so the last pass can't invent or duplicate them;
    /// section bullets and summary sentences are grounded against the
    /// transcript and dropped when nothing supports them. Partial drafts
    /// streamed while the model writes skip grounding (a half-written line
    /// would flicker in and out); the finished draft is always grounded.
    static func notes(
        from draft: FinalDraft,
        windows: [MeetingWindowNotes],
        fallbackTitle: String,
        context: MeetingNotesContext,
        grounding: Bool = true
    ) -> MeetingNotes {
        let ordered = windows.sorted { $0.start < $1.start }
        let windowLines = ordered.map { MeetingGrounding.parse($0.sourceText) }
        let allLines = windowLines.flatMap { $0 }
        let names = context.attendeeNames + Array(Set(allLines.map(\.speaker)))

        func supported(_ text: String) -> Bool {
            guard grounding else { return true }
            guard MeetingGrounding.unsupportedNames(text, in: allLines, allowed: names).isEmpty,
                  MeetingNoteRules.unspokenAppNames(in: text, lines: allLines, sourceApp: context.sourceApp).isEmpty else { return false }
            // The best two windows together: a bullet may merge a topic that
            // spans a window boundary, but must not be stitched from the
            // whole call.
            let ranked = windowLines.map { MeetingGrounding.support(text, in: $0) }.enumerated()
                .sorted { $0.element.matched > $1.element.matched }
            let top = ranked.prefix(2).flatMap { windowLines[$0.offset] }
            return MeetingGrounding.support(text, in: top).isSupported
        }

        let sections: [MeetingNotesSection] = draft.sections.compactMap { section in
            let heading = MeetingNoteRules.strippingAppNames(section.heading, sourceApp: context.sourceApp)
            guard !heading.isEmpty, !MeetingNotesCleanup.isListHeading(heading) else { return nil }
            let bullets = MeetingNotesCleanup.dedupedStrings(section.bullets.map(MeetingNotesCleanup.cleanedBullet))
                .filter { $0.lowercased() != heading.lowercased() && !MeetingNotesCleanup.isNonDecision($0) && supported($0) }
            return bullets.isEmpty ? nil : MeetingNotesSection(heading: heading, bullets: bullets)
        }

        let sentences = splitSentences(MeetingNotesCleanup.cleanedSummary(draft.summary)).filter(supported)
        let title = MeetingNoteRules.strippingAppNames(draft.title.trimmingCharacters(in: .whitespacesAndNewlines), sourceApp: context.sourceApp)
        let titleGrounded = !title.isEmpty && MeetingGrounding.unsupportedNames(title, in: allLines, allowed: names).isEmpty
            && MeetingGrounding.contentWords(title).contains { word in
                allLines.contains { MeetingGrounding.contentWords($0.text).contains { MeetingGrounding.sameWord(word, $0) } }
            }

        let state = rollingState(from: ordered)
        return MeetingNotes(
            title: titleGrounded ? title : fallbackTitle,
            summary: sentences.joined(separator: " "),
            sections: sections,
            decisions: state.decisions,
            actionItems: state.actionItems,
            followUps: MeetingNotesCleanup.meaningful(state.openQuestions).filter { !MeetingNotesCleanup.isNonDecision($0) }
        )
    }

    /// Notes without the final model pass (it failed or timed out): one
    /// section per topic from the stored records, so a call never ends with
    /// nothing.
    static func fallbackNotes(windows: [MeetingWindowNotes], title: String) -> MeetingNotes {
        let state = rollingState(from: windows)
        let sections = state.topics.prefix(8).map { MeetingNotesSection(heading: $0.title, bullets: Array($0.points.prefix(6))) }
        return MeetingNotes(
            title: title,
            summary: "",
            sections: Array(sections),
            decisions: state.decisions,
            actionItems: state.actionItems,
            followUps: MeetingNotesCleanup.meaningful(state.openQuestions)
        )
    }

    static func splitSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if ".?!".contains(character) {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { sentences.append(trimmed) }
                current = ""
            }
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { sentences.append(rest) }
        return sentences
    }
}
