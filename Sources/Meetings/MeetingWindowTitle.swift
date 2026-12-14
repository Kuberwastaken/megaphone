import AppKit
import CoreGraphics
import Foundation

/// Reads the call app's window title, to name a meeting from what's actually
/// on screen rather than trusting whatever calendar event is near in time.
///
/// Zoom/Meet/Teams put the meeting (or the other person) in the window or tab
/// title, so when a call doesn't match the calendar this still gets the name
/// right — and never pins the wrong attendees to it. Reading window titles
/// needs Screen Recording permission; without it `kCGWindowName` is empty and
/// this returns nil, so it's always best-effort on top of calendar matching.
enum MeetingWindowTitle {
    /// The cleaned title of the given app's frontmost window, or nil.
    static func current(for app: MeetingApp) -> String? {
        let pids = Set(app.bundleIDs.flatMap { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier)
        })
        guard !pids.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        // Normal-layer windows of this app, largest first (the call window).
        let titles: [String] = windows.compactMap { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let name = window[kCGWindowName as String] as? String, !name.isEmpty else { return nil }
            return name
        }
        let browserBundleID = app.isBrowser ? app.bundleIDs.first : nil
        for title in titles {
            if let cleaned = clean(title, appName: app.displayName, browserBundleID: browserBundleID) { return cleaned }
        }
        return nil
    }

    /// Strips app chrome and rejects generic titles. "Launch sync - Google Meet"
    /// → "Launch sync"; "Zoom Meeting" → nil.
    /// `browserBundleID` is the browser hosting the call, nil for native apps.
    static func clean(_ raw: String, appName: String, browserBundleID: String? = nil) -> String? {
        // For calls in a browser, the browser's own name and any profile
        // suffix after it first ("… - Google Chrome - Work (example.com)"),
        // which the suffix list below cannot express.
        let withoutBrowser = browserBundleID.map { BrowserTitle.clean(raw, ownerBundleID: $0) } ?? raw
        var title = withoutBrowser.replacingOccurrences(of: "\u{2014}", with: "-").replacingOccurrences(of: "\u{2013}", with: "-")
        // Trailing " - <service>" / " | <service>" chrome, applied repeatedly
        // ("Launch - Google Meet - Google Chrome").
        let suffixes = [
            "Google Chrome", "Chrome", "Safari", "Microsoft Edge", "Firefox", "Brave", "Arc",
            "Google Meet", "Meet", "Zoom", "Zoom Workplace", "Microsoft Teams", "Teams", "Webex", "Slack", "Discord",
            "Personal", "Work",
        ]
        var changed = true
        while changed {
            changed = false
            title = title.trimmingCharacters(in: .whitespaces)
            for sep in [" - ", " | "] {
                for suffix in suffixes where title.hasSuffix(sep + suffix) {
                    title = String(title.dropLast(sep.count + suffix.count))
                    changed = true
                }
            }
        }
        title = title.trimmingCharacters(in: .whitespaces)

        let lower = title.lowercased()
        let generic: Set<String> = [
            "", "zoom meeting", "zoom", "meet", "google meet", "microsoft teams", "teams", "webex",
            "meeting", "new tab", "untitled", "start a meeting", "join a meeting", "huddle", appName.lowercased(),
        ]
        if generic.contains(lower) { return nil }
        // A bare Google Meet room code ("abc-defg-hij") isn't a useful title.
        if lower.range(of: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#, options: .regularExpression) != nil { return nil }
        // A URL-looking or overly long title isn't either.
        if lower.hasPrefix("http") || title.count > 80 { return nil }
        return title
    }
}
