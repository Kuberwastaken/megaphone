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

/// One finalized stretch of speech from one source.
struct MeetingSegment: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var speaker: MeetingSpeaker
    /// Seconds from the start of the meeting.
    var start: TimeInterval
    var end: TimeInterval
    var text: String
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

/// One meeting, persisted as JSON and mirrored to Markdown.
struct MeetingRecord: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var title: String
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
    var rollingState = MeetingRollingState()
    var notes: MeetingNotes?
    var status: MeetingNotesStatus = .live
    /// Path of the Markdown file relative to the notes folder, once written.
    var markdownPath: String?

    var duration: TimeInterval {
        (endedAt ?? Date()).timeIntervalSince(startedAt)
    }
}
