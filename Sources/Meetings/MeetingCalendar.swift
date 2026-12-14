// MeetingCalendar.swift — Megaphone
//
// Finds the calendar event a detected call most likely belongs to: title, attendees (no rooms or
// resources), series identity for grouping, and whether it has a join link. Ranking: ongoing >
// starting soon > just ended, then events with a join link and other attendees, then the start
// closest to now. Declined, cancelled, and all-day events are ignored.
//
// Window, series, and join-link heuristics adapted from Muesli's CalendarMonitor (MIT, © 2026
// Pranav Hari). See THIRD_PARTY_NOTICES.md.

import EventKit
import Foundation

struct MeetingCalendarEvent {
    let title: String
    let attendees: [String]
    /// Set only for recurring events; groups a series' notes together.
    let seriesID: String?
    let hasMeetingLink: Bool
    /// Scheduled start and end, so the caller can judge how well the event
    /// fits the moment the call started.
    let start: Date
    let end: Date
}

enum MeetingCalendar {
    /// EventKit isn't thread-safe; every read goes through this queue.
    static let queue = DispatchQueue(label: "com.kuberwastaken.megaphone.calendar")
    static let store = EKEventStore()

    static var isAuthorized: Bool {
        EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    static var needsPermission: Bool {
        EKEventStore.authorizationStatus(for: .event) == .notDetermined
    }

    static func requestAccess() async -> Bool {
        do {
            let granted = try await store.requestFullAccessToEvents()
            if granted { store.refreshSourcesIfNecessary() }
            return granted
        } catch {
            return false
        }
    }

    /// The calendar event in progress right now (if any), used to title a
    /// call and list who's on it. `app` is the detected call app, for logging.
    static func currentEvent(at now: Date = Date(), app: MeetingApp? = nil) -> MeetingCalendarEvent? {
        guard isAuthorized else { return nil }
        return queue.sync { bestEvent(at: now) }
    }

    private static func bestEvent(at now: Date) -> MeetingCalendarEvent? {
        let window: TimeInterval = 10 * 60
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-window),
                                                 end: now.addingTimeInterval(window), calendars: nil)
        typealias Rank = (Int, Int, Int, TimeInterval)
        var best: (rank: Rank, event: MeetingCalendarEvent)?
        for event in store.events(matching: predicate) {
            guard !event.isAllDay, event.status != .canceled,
                  let start = event.startDate, let end = event.endDate, end > start else { continue }
            let participants = event.attendees ?? []
            if participants.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) { continue }

            let others = participants.filter {
                !$0.isCurrentUser && $0.participantType != .room && $0.participantType != .resource
            }
            let hasLink = meetingURL(in: event) != nil
            // "Lunch" or "Focus" blocks aren't meetings.
            guard hasLink || !others.isEmpty else { continue }

            // Only an event in progress now can be this call: join up to 2
            // minutes early, keep up to 5 past the scheduled end. A nearby
            // event that isn't actually happening must not title the call.
            guard start.addingTimeInterval(-120) <= now, now < end.addingTimeInterval(300) else { continue }
            let ongoing = (start <= now && now < end) ? 0 : 1
            let rank: Rank = (ongoing, hasLink ? 0 : 1, others.isEmpty ? 1 : 0, abs(start.timeIntervalSince(now)))
            if let current = best, !(rank < current.rank) { continue }

            let names = others.compactMap { participant -> String? in
                if let name = participant.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
                let raw = participant.url.absoluteString
                return raw.lowercased().hasPrefix("mailto:") ? String(raw.dropFirst(7)) : nil
            }
            let isRecurring = event.hasRecurrenceRules || event.isDetached
            let title = (event.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            best = (rank, MeetingCalendarEvent(
                title: title.isEmpty ? "Untitled meeting" : title,
                attendees: Array(names.prefix(12)),
                seriesID: isRecurring ? (event.calendarItemExternalIdentifier ?? event.calendarItemIdentifier) : nil,
                hasMeetingLink: hasLink,
                start: start,
                end: end
            ))
        }
        return best?.event
    }

    /// The join link from the event URL, location, or notes (Outlook SafeLinks are decoded).
    static func meetingURL(in event: EKEvent) -> URL? {
        var haystacks: [String] = []
        if let url = event.url { haystacks.append(url.absoluteString) }
        if let location = event.location { haystacks.append(location) }
        if let notes = event.notes {
            haystacks.append(notes)
            if let decoded = notes.removingPercentEncoding, decoded != notes { haystacks.append(decoded) }
        }
        return haystacks.lazy.compactMap(firstMeetingURL(in:)).first
    }

    static func firstMeetingURL(in text: String) -> URL? {
        guard let regex = meetingURLRegex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let matchRange = Range(match.range, in: text) else { return nil }
        var candidate = String(text[matchRange])
        while let last = candidate.last, ".,;:!?".contains(last) { candidate.removeLast() }
        return URL(string: candidate)
    }

    private static let meetingURLRegex: NSRegularExpression? = {
        let tail = #"[^\s<>"')\]]*"#
        let patterns = [
            #"https?://[a-z0-9.-]*zoom\.us/(?:j|my|w|s|wc/join)/"# + tail,
            #"https?://meet\.google\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}"# + tail,
            #"https?://teams\.microsoft\.com/l/meetup-join/"# + tail,
            #"https?://teams\.(?:microsoft|live)\.com/meet/"# + tail,
            #"https?://[a-z0-9.-]*webex\.com/(?:meet/|join/|[a-z0-9.-]+/j\.php)"# + tail,
            #"https?://[a-z0-9.-]*chime\.aws/"# + tail,
            #"https?://facetime\.apple\.com/join"# + tail,
            #"https?://app\.slack\.com/huddle/"# + tail,
            #"https?://(?:discord\.gg|discord\.com/channels)/"# + tail,
        ]
        return try? NSRegularExpression(pattern: patterns.joined(separator: "|"), options: [.caseInsensitive])
    }()
}
