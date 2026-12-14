import Foundation

// Data model for meeting notes. Everything here is plain Codable values so it
// can be persisted as JSON, rendered to Markdown, and unit-tested without any
// audio or model dependencies.

/// Who said a transcript segment. Speakers are separated by audio source: the
/// microphone is the user, the call's system audio is everyone else.
enum MeetingSpeaker: String, Codable, Sendable {
    case me
    case them

    var label: String {
        switch self {
        case .me: return "You"
        case .them: return "Them"
        }
    }
}

enum MeetingPerson {
    /// A short display name for a calendar attendee:
    /// "sam.r@example.com" → "Sam", "Priya Shah" → "Priya".
    static func shortName(_ attendee: String) -> String {
        let trimmed = attendee.trimmingCharacters(in: .whitespaces)
        let token: String
        if trimmed.contains("@") {
            let local = trimmed.split(separator: "@").first.map(String.init) ?? trimmed
            token = local.split(whereSeparator: { ".-_+".contains($0) }).first.map(String.init) ?? local
        } else {
            token = trimmed.split(separator: " ").first.map(String.init) ?? trimmed
        }
        guard let first = token.first else { return trimmed }
        return first.uppercased() + token.dropFirst()
    }
}

/// One finalized stretch of speech from one source.
struct MeetingSegment: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var speaker: MeetingSpeaker
    /// Seconds from the start of the meeting.
    var start: TimeInterval
    var end: TimeInterval
    var text: String
    /// A refined speaker label from diarization, when available: a specific
    /// person ("Priya") or a within-track slot ("In-room 2", "Speaker 3").
    /// `speaker` stays the capture track (me/them) for colouring and echo
    /// handling; this is the finer identity shown to the reader. Optional so
    /// meetings saved before diarization keep decoding.
    var speakerLabel: String?
    /// When each word was said, from the recogniser. Optional: meetings saved
    /// before word timing was kept have segment-level times only, and the
    /// transcript is built from those instead.
    var wordTimings: MeetingWordTimings?
}

/// The recogniser's per-word timing for one segment, as compact parallel
/// arrays. `words` is the recogniser's own wording: cleanup and corrections
/// may rewrite the segment's text later, so readers align the two rather
/// than assume they match word for word.
struct MeetingWordTimings: Codable, Equatable, Sendable {
    var words: [String]
    /// Seconds from the segment's start, rounded to 10 ms.
    var starts: [Double]
    var ends: [Double]

    /// Parallel arrays of the same, non-zero length.
    var isUsable: Bool {
        !words.isEmpty && words.count == starts.count && words.count == ends.count
    }
}

struct MeetingActionItem: Codable, Equatable, Sendable {
    var task: String
    var owner: String?
}

/// A discussion topic the rolling summarizer has seen, with the meeting time
/// it started so notes can link back into the transcript.
struct MeetingTopic: Codable, Equatable, Sendable {
    var title: String
    var points: [String]
    var startSeconds: TimeInterval
}

/// The compact, continuously updated digest of everything said so far. Each
/// update sees only this state plus the newest transcript chunk, so it always
/// fits the on-device model's context no matter how long the meeting runs.
struct MeetingRollingState: Codable, Equatable, Sendable {
    var topics: [MeetingTopic] = []
    var decisions: [String] = []
    var actionItems: [MeetingActionItem] = []
    var openQuestions: [String] = []
    /// Meeting time up to which the transcript has been folded in.
    var coveredUntil: TimeInterval = 0

    var isEmpty: Bool {
        topics.isEmpty && decisions.isEmpty && actionItems.isEmpty && openQuestions.isEmpty
    }
}

/// One line of a window's notes — a key point, decision, task, or open
/// question — tied to the transcript line that supports it.
struct MeetingNoteLine: Codable, Equatable, Sendable {
    var text: String
    /// The speaker label exactly as the transcript shows it ("You", a name,
    /// "Speaker 2"). For a task it is the person who took it on; nil means
    /// unassigned (or, for a question, nobody in particular).
    var speaker: String?
    /// Transcript time of the supporting line, so notes link back into the
    /// transcript and coverage can be measured.
    var seconds: TimeInterval
    /// A short title of what a key point is about; nil for other lines.
    var topic: String?

    init(text: String, speaker: String? = nil, seconds: TimeInterval, topic: String? = nil) {
        self.text = text
        self.speaker = speaker
        self.seconds = seconds
        self.topic = topic
    }
}

/// The notes for one stretch (about three minutes of speech) of a meeting,
/// summarised on its own and stored on the meeting. Windows are never
/// rewritten by later ones, so nothing said early can be crowded out or
/// overwritten as the call goes on.
struct MeetingWindowNotes: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case mapped
        /// The model couldn't summarise this stretch; retried when the call
        /// ends, and reported as "notes incomplete" if it still fails.
        case failed
    }

    /// Meeting time of the window's first and last transcript lines.
    var start: TimeInterval
    var end: TimeInterval
    var state: State
    /// Model calls spent on this stretch so far.
    var attempts: Int
    /// The transcript lines the window was summarised from. Lets the final
    /// pass tell whether speaker labelling or corrections changed the text
    /// enough to summarise it again, and is what every line is checked against.
    var sourceText: String
    var points: [MeetingNoteLine] = []
    var decisions: [MeetingNoteLine] = []
    var tasks: [MeetingNoteLine] = []
    var questions: [MeetingNoteLine] = []

    init(start: TimeInterval, end: TimeInterval, state: State, attempts: Int, sourceText: String,
         points: [MeetingNoteLine] = [], decisions: [MeetingNoteLine] = [],
         tasks: [MeetingNoteLine] = [], questions: [MeetingNoteLine] = []) {
        self.start = start
        self.end = end
        self.state = state
        self.attempts = attempts
        self.sourceText = sourceText
        self.points = points
        self.decisions = decisions
        self.tasks = tasks
        self.questions = questions
    }

    private enum CodingKeys: String, CodingKey {
        case start, end, state, attempts, sourceText, points, decisions, tasks, questions
    }

    /// Tolerant decoding, like `MeetingRecord`, so fields added later never
    /// stop a saved meeting from loading.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.decodeIfPresent(TimeInterval.self, forKey: .start) ?? 0
        end = try c.decodeIfPresent(TimeInterval.self, forKey: .end) ?? start
        state = try c.decodeIfPresent(State.self, forKey: .state) ?? .failed
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        sourceText = try c.decodeIfPresent(String.self, forKey: .sourceText) ?? ""
        points = try c.decodeIfPresent([MeetingNoteLine].self, forKey: .points) ?? []
        decisions = try c.decodeIfPresent([MeetingNoteLine].self, forKey: .decisions) ?? []
        tasks = try c.decodeIfPresent([MeetingNoteLine].self, forKey: .tasks) ?? []
        questions = try c.decodeIfPresent([MeetingNoteLine].self, forKey: .questions) ?? []
    }
}

struct MeetingNotesSection: Codable, Equatable, Sendable {
    var heading: String
    var bullets: [String]
}

/// The finished, user-facing notes for a meeting.
struct MeetingNotes: Codable, Equatable, Sendable {
    var title: String
    var summary: String
    var sections: [MeetingNotesSection]
    var decisions: [String]
    var actionItems: [MeetingActionItem]
    var followUps: [String]

    /// Every piece of text in the notes, for search and retrieval.
    var allText: [String] {
        [summary] + sections.flatMap { [$0.heading] + $0.bullets } + decisions + actionItems.map(\.task) + followUps
    }
}

enum MeetingNotesStatus: String, Codable, Sendable {
    /// Still recording; rolling notes may be partial.
    case live
    /// Recording ended; final notes are being written.
    case processing
    case ready
    /// The on-device model was unavailable; transcript and the user's own
    /// notes are still saved.
    case transcriptOnly
}

/// Where a meeting's title came from. Only generic and AI titles may be
/// replaced automatically; calendar and user titles are never overwritten.
enum MeetingTitleSource: String, Codable, Sendable {
    case generic
    case calendar
    case user
    case ai

    var isReplaceable: Bool { self == .generic || self == .ai }
}

/// Note layouts. `standard` lets the model choose sections; the others ask
/// for specific sections in order. Picked automatically from the title.
enum MeetingTemplate: String, Codable, CaseIterable, Sendable {
    case standard
    case oneOnOne
    case standup
    case sales
    case retro
    case interview

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .oneOnOne: return "1:1"
        case .standup: return "Standup"
        case .sales: return "Sales call"
        case .retro: return "Retrospective"
        case .interview: return "Interview"
        }
    }

    /// Section headings the final notes should use, in order. Empty means the
    /// model picks themed sections itself.
    var sections: [String] {
        switch self {
        case .standard: return []
        case .oneOnOne: return ["Updates", "Wins and challenges", "Feedback", "Goals"]
        case .standup: return ["Yesterday", "Today", "Blockers"]
        case .sales: return ["Company and situation", "Pain points", "Goals", "Budget and timeline", "Objections"]
        case .retro: return ["What went well", "What didn't", "What to change"]
        case .interview: return ["Background", "Strengths", "Concerns", "Overall impression"]
        }
    }

    /// Chooses a template from a meeting or calendar title.
    static func suggested(forTitle title: String) -> MeetingTemplate {
        let lower = " " + title.lowercased() + " "
        let rules: [(MeetingTemplate, [String])] = [
            (.standup, ["standup", "stand-up", "stand up", "daily sync", "scrum"]),
            (.oneOnOne, ["1:1", "1-1", "1on1", "one on one", "one-on-one", " <> "]),
            (.retro, ["retro", "retrospective", "postmortem", "post-mortem"]),
            (.interview, ["interview", "screen with", "hiring loop"]),
            (.sales, ["demo", "discovery", "sales", "prospect", "pitch"]),
        ]
        return rules.first { _, keywords in keywords.contains { lower.contains($0) } }?.0 ?? .standard
    }
}

/// One meeting, persisted as JSON and mirrored to Markdown.
struct MeetingRecord: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var title: String
    var titleSource: MeetingTitleSource = .generic
    var template: MeetingTemplate = .standard
    var startedAt: Date
    var endedAt: Date?
    /// Display name of the app the call happened in ("Zoom", "Google Meet").
    var sourceApp: String?
    var sourceBundleID: String?
    var calendarEventTitle: String?
    var attendees: [String] = []
    /// Groups recurring meetings (calendar series, or a normalized title).
    var seriesKey: String?
    var userNotes: String = ""
    var segments: [MeetingSegment] = []
    /// Live notes shown during the call. For meetings recorded with window
    /// notes this is derived from `noteWindows`; older meetings stored it
    /// directly, so it stays persisted for them (and for older app versions).
    var rollingState = MeetingRollingState()
    /// The per-window notes the final notes are built from, in time order.
    /// Empty for meetings recorded before window notes existed.
    var noteWindows: [MeetingWindowNotes] = []
    var notes: MeetingNotes?
    var status: MeetingNotesStatus = .live
    /// Why the notes are missing or incomplete, in words for the reader
    /// (e.g. part of the call couldn't be summarised). nil when all is well.
    var notesIssue: String?
    /// Path of the Markdown file relative to the notes folder, once written.
    var markdownPath: String?

    var duration: TimeInterval {
        (endedAt ?? Date()).timeIntervalSince(startedAt)
    }

    var durationMinutes: Int { Int((duration / 60).rounded()) }

    /// A finished call with a transcript whose notes are missing or were
    /// left incomplete: the model can be asked to write them again.
    var needsNotes: Bool {
        guard !segments.isEmpty else { return false }
        switch status {
        case .transcriptOnly: return true
        case .ready: return notesIssue != nil
        case .live, .processing: return false
        }
    }

    /// The final notes' action items, or the live digest's while recording.
    var actionItems: [MeetingActionItem] { notes?.actionItems ?? rollingState.actionItems }

    /// The other party's name when the meeting is a 1:1 with one known
    /// attendee. nil for group calls: a mixed remote stream can't be split by
    /// person without speaker diarization, which macOS doesn't provide.
    var remoteSpeakerName: String? {
        guard attendees.count == 1, let only = attendees.first, !only.isEmpty else { return nil }
        return MeetingPerson.shortName(only)
    }

    /// Display name for a transcript speaker: "You", the other person's name in
    /// a 1:1, or "Them".
    func label(for speaker: MeetingSpeaker) -> String {
        switch speaker {
        case .me: return "You"
        case .them: return remoteSpeakerName ?? "Them"
        }
    }

    init(title: String, startedAt: Date) {
        self.title = title
        self.startedAt = startedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, titleSource, template, startedAt, endedAt, sourceApp, sourceBundleID, calendarEventTitle
        case attendees, seriesKey, userNotes, segments, rollingState, noteWindows, notes, status, notesIssue, markdownPath
    }

    /// Tolerant decoding: fields added in later versions fall back to their
    /// defaults, so older saved meetings keep loading.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decode(String.self, forKey: .title)
        titleSource = try c.decodeIfPresent(MeetingTitleSource.self, forKey: .titleSource) ?? .generic
        template = try c.decodeIfPresent(MeetingTemplate.self, forKey: .template) ?? .standard
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        sourceApp = try c.decodeIfPresent(String.self, forKey: .sourceApp)
        sourceBundleID = try c.decodeIfPresent(String.self, forKey: .sourceBundleID)
        calendarEventTitle = try c.decodeIfPresent(String.self, forKey: .calendarEventTitle)
        attendees = try c.decodeIfPresent([String].self, forKey: .attendees) ?? []
        seriesKey = try c.decodeIfPresent(String.self, forKey: .seriesKey)
        userNotes = try c.decodeIfPresent(String.self, forKey: .userNotes) ?? ""
        segments = try c.decodeIfPresent([MeetingSegment].self, forKey: .segments) ?? []
        rollingState = try c.decodeIfPresent(MeetingRollingState.self, forKey: .rollingState) ?? MeetingRollingState()
        noteWindows = try c.decodeIfPresent([MeetingWindowNotes].self, forKey: .noteWindows) ?? []
        notes = try c.decodeIfPresent(MeetingNotes.self, forKey: .notes)
        status = try c.decodeIfPresent(MeetingNotesStatus.self, forKey: .status) ?? .ready
        notesIssue = try c.decodeIfPresent(String.self, forKey: .notesIssue)
        markdownPath = try c.decodeIfPresent(String.self, forKey: .markdownPath)
    }
}
