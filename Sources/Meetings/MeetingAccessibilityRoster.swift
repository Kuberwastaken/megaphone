import AppKit
import ApplicationServices
import Foundation
import os

private let rosterLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "MeetingRoster")

// Reads the meeting app's participant roster from its Accessibility tree, so a
// group call can name "Them" with the actual people on it even when there's no
// calendar event. This is how Hyprnote (AXSnapshotReader), meeting-transcriber
// (ParticipantReader) and muesli all do it — read-only static text, a bounded
// walk, no screenshots. It's strictly best-effort on top of calendar matching:
// Accessibility must be granted, the app must expose a roster, and a hung app
// must never stall capture, so the whole read runs on a tight time budget.

/// Pure filtering of raw accessibility text into plausible participant names.
/// The meeting apps surface a lot of chrome ("Mute", "Share screen", counts,
/// timestamps) alongside names; this keeps only name-shaped strings. Ported
/// from meeting-transcriber's `filterParticipantNames` (MIT).
enum ParticipantNameFilter {
    /// UI words that mark a string as a control or status, not a person.
    private static let skipWords: Set<String> = [
        "mute", "unmute", "camera", "video", "share", "screen", "chat", "people",
        "participants", "raise", "hand", "reactions", "more", "leave", "end", "join",
        "record", "recording", "present", "presenting", "stop", "start", "settings",
        "view", "speaker", "gallery", "pin", "spotlight", "remove", "admit", "waiting",
        "organizer", "host", "guest", "presenters", "attendees", "everyone", "you",
        "in", "the", "meeting", "call", "add", "invite", "search", "menu", "close",
        "minimize", "maximize", "copy", "link", "info", "details", "layout",
    ]

    static func clean(_ candidates: [String]) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for raw in candidates {
            guard let name = normalize(raw) else { continue }
            let key = name.lowercased()
            if seen.contains(key) { continue }
            seen.insert(key)
            names.append(name)
        }
        return names
    }

    /// Returns a cleaned name, or nil if the string is chrome/noise.
    static func normalize(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Meet/Zoom often suffix the speaker's own tile with "(you)".
        for suffix in [" (you)", " (You)", ", you", " (Host)", " (host)", " (Guest)", " (Organizer)"] {
            if text.hasSuffix(suffix) { text = String(text.dropLast(suffix.count)) }
        }
        text = text.trimmingCharacters(in: .whitespaces)

        guard text.count > 1, text.count <= 60 else { return nil }
        let lower = text.lowercased()
        // All of it is a single control word, or a known chrome phrase.
        if skipWords.contains(lower) { return nil }
        // Navigation glyphs, trailing colons (labels), URLs, paths, counts.
        if text.contains("→") || text.contains("›") || text.contains("»") { return nil }
        if text.hasSuffix(":") { return nil }
        if lower.contains("://") || lower.hasPrefix("http") { return nil }
        for fragment in [".com", ".org", ".net", ".ai", ".io", ".co/"] where lower.contains(fragment) { return nil }
        if text.contains("/") || text.contains("\\") { return nil }
        // Any digit marks a count ("5 participants"), a timestamp ("12:34"), or
        // a room number — display names don't carry them.
        if text.contains(where: \.isNumber) { return nil }
        // A first word that is a control word ("Mute Priya", "Pin Alex").
        if let first = lower.split(separator: " ").first, skipWords.contains(String(first)) { return nil }
        return text
    }
}

/// A bounded, read-only walk of a running app's Accessibility tree to pull its
/// participant roster. Every attribute read goes through a wall-clock budget
/// and a per-element messaging timeout so a slow or hung meeting app can never
/// freeze the recorder. Modelled on meeting-transcriber's `RosterWalk` (MIT).
enum MeetingAXRoster {
    /// Per-element messaging timeout and the whole-read budget.
    static let callTimeout: Float = 1
    static let readBudget: TimeInterval = 2

    /// Container accessibility identifiers known to hold the roster.
    private static let panelIdentifiers = ["roster-list", "people-pane", "participant-list", "roster-container"]
    private static let listRoles = ["AXList", "AXTable", "AXOutline"]

    /// Reads the roster from the first running process of any of these bundle
    /// IDs (the call app) that exposes one. Call off the main thread: the walk
    /// can block up to `readBudget` seconds.
    static func read(bundleIDs: [String]) -> [String]? {
        let pids = bundleIDs.flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).map(\.processIdentifier)
        }
        for pid in Set(pids) {
            if let names = read(pid: pid), !names.isEmpty { return names }
        }
        return nil
    }

    /// Reads the roster for the given process, or nil when Accessibility isn't
    /// granted, the app doesn't expose one, or the budget runs out.
    static func read(pid: pid_t, trusted: Bool = AXIsProcessTrusted()) -> [String]? {
        guard trusted else { return nil }
        let walk = Walk(deadline: ProcessInfo.processInfo.systemUptime + readBudget)
        let app = AXUIElementCreateApplication(pid)
        let names = roster(app, walk: walk)
        if let names, !names.isEmpty {
            os_log(.info, log: rosterLog, "roster: %d participants from accessibility", names.count)
            return names
        }
        return nil
    }

    private static func roster(_ app: AXUIElement, walk: Walk) -> [String]? {
        // Read the window title first (cheap) but prefer a real panel; return
        // the title only as a last resort so a big tree doesn't eat the budget.
        let titleNames = windowTitleNames(app, walk: walk)

        for identifier in panelIdentifiers {
            guard !walk.isOver else { break }
            if let panel = firstElement(app, matchingIdentifier: identifier, walk: walk) {
                let names = ParticipantNameFilter.clean(textValues(panel, walk: walk, maxDepth: 6))
                if !names.isEmpty, !walk.isOver { return names }
            }
        }

        for role in listRoles {
            guard !walk.isOver else { break }
            for container in elements(app, matchingRole: role, walk: walk) {
                guard let children = walk.attribute(container, kAXChildrenAttribute) as? [AXUIElement],
                      children.count >= 2 else { continue }
                let rows = children.compactMap { textValues($0, walk: walk, maxDepth: 5).first }
                let names = ParticipantNameFilter.clean(rows)
                if names.count >= 2, !walk.isOver { return names }
            }
        }

        return titleNames
    }

    /// Parses "Alice, Bob, Carol | Zoom Meeting"-style window titles.
    private static func windowTitleNames(_ app: AXUIElement, walk: Walk) -> [String]? {
        for window in elements(app, matchingRole: kAXWindowRole as String, walk: walk, maxDepth: 1) {
            guard let title = walk.attribute(window, kAXTitleAttribute) as? String else { continue }
            for separator in [" | ", " — ", " - "] where title.contains(separator) {
                let head = title.components(separatedBy: separator).first ?? title
                if head.contains(",") {
                    let names = ParticipantNameFilter.clean(head.components(separatedBy: ","))
                    if names.count >= 2 { return names }
                }
            }
        }
        return nil
    }

    // MARK: Bounded AX traversal

    /// Enforces the read budget and per-element timeout; trips `isOver` the
    /// moment the app stops answering so every pending walk unwinds at once.
    private final class Walk {
        private let deadline: TimeInterval
        private(set) var isOver = false
        init(deadline: TimeInterval) { self.deadline = deadline }

        func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
            guard !isOver else { return nil }
            guard ProcessInfo.processInfo.systemUptime < deadline else { isOver = true; return nil }
            AXUIElementSetMessagingTimeout(element, MeetingAXRoster.callTimeout)
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            if error == .cannotComplete { isOver = true }
            return value
        }
    }

    private static func firstElement(_ element: AXUIElement, matchingIdentifier id: String, walk: Walk, depth: Int = 0, maxDepth: Int = 25) -> AXUIElement? {
        if depth > maxDepth || walk.isOver { return nil }
        if let value = walk.attribute(element, "AXIdentifier") as? String, value == id { return element }
        guard let children = walk.attribute(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children {
            if let found = firstElement(child, matchingIdentifier: id, walk: walk, depth: depth + 1, maxDepth: maxDepth) { return found }
        }
        return nil
    }

    private static func elements(_ element: AXUIElement, matchingRole role: String, walk: Walk, depth: Int = 0, maxDepth: Int = 25) -> [AXUIElement] {
        if depth > maxDepth || walk.isOver { return [] }
        var results: [AXUIElement] = []
        if let value = walk.attribute(element, kAXRoleAttribute) as? String, value == role { results.append(element) }
        if let children = walk.attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
            for child in children {
                results.append(contentsOf: elements(child, matchingRole: role, walk: walk, depth: depth + 1, maxDepth: maxDepth))
            }
        }
        return results
    }

    private static func textValues(_ element: AXUIElement, walk: Walk, depth: Int = 0, maxDepth: Int = 10) -> [String] {
        if depth > maxDepth || walk.isOver { return [] }
        var texts: [String] = []
        if let role = walk.attribute(element, kAXRoleAttribute) as? String, role == (kAXStaticTextRole as String) {
            for attribute in [kAXValueAttribute, kAXTitleAttribute] as [String] {
                if let value = walk.attribute(element, attribute) as? String {
                    let trimmed = value.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { texts.append(trimmed) }
                }
            }
        }
        if let children = walk.attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
            for child in children { texts.append(contentsOf: textValues(child, walk: walk, depth: depth + 1, maxDepth: maxDepth)) }
        }
        return texts
    }
}
