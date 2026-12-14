import AppKit
import EventKit
import Foundation
import SwiftUI

// Local integrations for meeting notes. Everything here talks to apps on this
// Mac (Calendar, Reminders, Mail, Obsidian, the share menu) — no accounts or
// network calls, so the "nothing leaves your Mac" promise holds. Calendars
// from Google, Outlook/Exchange, and iCloud all arrive through macOS
// Calendar once the account is added in System Settings → Internet Accounts.

// MARK: - Ask your meetings

/// Streams answers to questions about saved meetings: across all of them
/// (retrieval picks the relevant ones) or about one meeting.
@MainActor
final class MeetingAssistant: ObservableObject {
    @Published var question = ""
    @Published private(set) var answer = ""
    @Published private(set) var isAnswering = false
    /// Meetings the answer was drawn from, for "from …" chips.
    @Published private(set) var sources: [MeetingRecord] = []

    private var task: Task<Void, Never>?

    func ask(about meeting: MeetingRecord? = nil) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        task?.cancel()
        let terms = MeetingRetrieval.terms(in: question)
        let pool = meeting.map { [$0] } ?? MeetingRetrieval.rank(MeetingStore.shared.meetings, question: question)
        // One meeting gets the whole budget; several share it.
        let perMeeting = meeting == nil ? 1_800 : 7_000
        let punctuation = MeetingTranscript.savedPunctuationStyle
        let blocks = pool.map {
            MeetingRetrieval.contextBlock(for: $0, terms: terms, maxCharacters: perMeeting, punctuation: punctuation)
        }
        sources = pool
        answer = ""
        isAnswering = true
        task = Task {
            defer { isAnswering = false }
            do {
                for try await text in try await MeetingSummarizer.shared.streamAnswer(question: question, contextBlocks: blocks) {
                    answer = text
                }
            } catch is CancellationError {
            } catch {
                answer = "Couldn't answer that: \(error.localizedDescription)"
            }
        }
    }

    func clear() {
        task?.cancel()
        question = ""
        answer = ""
        sources = []
        isAnswering = false
    }
}

// MARK: - Calendar extras

struct UpcomingMeeting: Identifiable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let joinURL: URL?
    let attendeeCount: Int
}

extension MeetingCalendar {
    /// The rest of today's meetings (with a join link or other people), for
    /// the "Up next" list.
    static func upcoming(within hours: Double = 12, now: Date = Date()) -> [UpcomingMeeting] {
        guard isAuthorized else { return [] }
        return queue.sync { upcomingEvents(within: hours, now: now) }
    }

    private static func upcomingEvents(within hours: Double, now: Date) -> [UpcomingMeeting] {
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-15 * 60),
                                                 end: now.addingTimeInterval(hours * 3_600), calendars: nil)
        return store.events(matching: predicate)
            .filter { event in
                // Only events that haven't started yet: "Coming up" should
                // never list a meeting that's already happening or happened.
                guard !event.isAllDay, event.status != .canceled,
                      let start = event.startDate, start > now.addingTimeInterval(60) else { return false }
                let declined = (event.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .declined }
                let others = (event.attendees ?? []).filter { !$0.isCurrentUser && $0.participantType == .person }
                return !declined && (meetingURL(in: event) != nil || !others.isEmpty)
            }
            .sorted { $0.startDate < $1.startDate }
            .prefix(5)
            .map { event in
                UpcomingMeeting(
                    id: event.calendarItemIdentifier + "\(event.startDate.timeIntervalSince1970)",
                    title: (event.title ?? "").isEmpty ? "Untitled meeting" : event.title!,
                    start: event.startDate,
                    end: event.endDate,
                    joinURL: meetingURL(in: event),
                    attendeeCount: (event.attendees ?? []).filter { !$0.isCurrentUser }.count
                )
            }
    }

    /// Calendar accounts macOS syncs (Google, Exchange, iCloud…), for display.
    static func connectedAccounts() -> [String] {
        guard isAuthorized else { return [] }
        let titles = queue.sync { store.calendars(for: .event).compactMap { $0.source?.title } }
        var seen = Set<String>()
        return titles.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

// MARK: - Reminders

enum MeetingReminders {
    enum Failure: LocalizedError {
        case denied
        case noList

        var errorDescription: String? {
            switch self {
            case .denied: return "Megaphone isn't allowed to add reminders. Allow it in System Settings → Privacy & Security → Reminders."
            case .noList: return "There's no Reminders list to add to."
            }
        }
    }

    /// Adds each action item as a reminder in the default list, with the
    /// meeting in the notes. Returns how many were added.
    @discardableResult
    static func add(_ items: [MeetingActionItem], from record: MeetingRecord) async throws -> Int {
        let store = EKEventStore()
        guard try await store.requestFullAccessToReminders() else { throw Failure.denied }
        guard let list = store.defaultCalendarForNewReminders() else { throw Failure.noList }
        let date = record.startedAt.formatted(date: .abbreviated, time: .shortened)
        for item in items {
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = list
            reminder.title = item.owner.map { "\(item.task) (\($0))" } ?? item.task
            reminder.notes = "From \u{201C}\(record.title)\u{201D}, \(date)"
            try store.save(reminder, commit: false)
        }
        try store.commit()
        return items.count
    }
}

// MARK: - Mail, Obsidian

enum MeetingExport {
    /// Opens a Mail draft with the given body, addressed to attendees whose
    /// calendar entries are email addresses.
    static func composeEmail(subject: String, body: String, attendees: [String]) {
        guard let service = NSSharingService(named: .composeEmail) else { return }
        service.subject = subject
        service.recipients = attendees.filter { $0.contains("@") }
        service.perform(withItems: [body])
    }

    /// The Obsidian vault containing `url`, if any (a folder with `.obsidian`).
    static func obsidianVault(containing url: URL) -> URL? {
        var folder = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        while folder.path != "/" {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".obsidian").path) { return folder }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }

    static func openInObsidian(_ file: URL) {
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: file.path)]
        if let url = components.url { NSWorkspace.shared.open(url) }
    }
}

extension MeetingSummarizer {
    /// A short follow-up email from the notes, written on-device. Streams text.
    func streamFollowUpEmail(for record: MeetingRecord) async throws -> AsyncThrowingStream<String, Error> {
        try ensureAvailable()
        let block = MeetingRetrieval.contextBlock(for: record, terms: [], maxCharacters: 5_000)
        return streamText(
            instructions: """
            You write short, friendly follow-up emails after meetings, from the notes given. Open with one line of \
            thanks, give a brief recap, then the decisions and the action items with owners as short lists. Plain \
            text with no Markdown (no asterisks or pound signs; use "- " for list items), no subject line, no placeholders \
            like [Name], and never invent anything that isn't in the notes.
            """,
            prompt: block,
            maxTokens: 500
        )
    }
}
