import Foundation

struct AppSelectionSnapshot {
    let appName: String?
    let bundleIdentifier: String?
    let windowTitle: String?
    let selectedText: String?
    /// False when the selection could not be read in time: a nil
    /// `selectedText` then means "unknown", not "nothing selected".
    var complete = true
}

struct AppContext {
    let appName: String?
    let bundleIdentifier: String?
    let windowTitle: String?
    let selectedText: String?
    let textBeforeCaret: String?
    let currentActivity: String
    /// The browser page's URL, when the app is a browser that reported one.
    var documentURL: String? = nil
    /// The snapshot this context was built from, for classifiers such as
    /// `PromptSurface`. Nil for contexts not read from the screen.
    var windowContext: WindowContextSnapshot? = nil

    var contextSummary: String {
        currentActivity
    }
}

/// Dictation's view of what is in front of the user. A thin adapter over
/// `WindowContextProvider`, which makes the Accessibility reads; this type
/// maps its snapshots onto the `AppContext` shape the dictation pipeline
/// uses. Megaphone is local-only; nothing here talks to a network. The
/// capture entry points live in AppContextService+Capture.swift.
final class AppContextService {
    static func selectionSnapshot(from snapshot: WindowContextSnapshot) -> AppSelectionSnapshot {
        AppSelectionSnapshot(
            appName: snapshot.appName,
            bundleIdentifier: snapshot.bundleIdentifier,
            windowTitle: snapshot.windowTitle ?? snapshot.appName,
            selectedText: snapshot.selectedText,
            complete: snapshot.selectionKnown
        )
    }

    static func appContext(from snapshot: WindowContextSnapshot) -> AppContext {
        guard snapshot.processIdentifier != nil || snapshot.appName != nil || snapshot.bundleIdentifier != nil else {
            return AppContext(
                appName: nil,
                bundleIdentifier: nil,
                windowTitle: nil,
                selectedText: nil,
                textBeforeCaret: nil,
                currentActivity: "You are dictating in an unrecognized context.",
                windowContext: snapshot
            )
        }
        // Without a title, the app name stands in only when the capture was
        // complete; after a timeout the title is unknown, not absent.
        let windowTitle = snapshot.windowTitle ?? (snapshot.complete ? snapshot.appName : nil)
        let selectedText = CaretText.flattened(snapshot.selectedText)
        return AppContext(
            appName: snapshot.appName,
            bundleIdentifier: snapshot.bundleIdentifier,
            windowTitle: windowTitle,
            selectedText: selectedText,
            textBeforeCaret: snapshot.textBeforeCaret,
            currentActivity: localActivity(
                appName: snapshot.appName,
                bundleIdentifier: snapshot.bundleIdentifier,
                selectedText: selectedText,
                windowTitle: windowTitle
            ),
            documentURL: snapshot.documentURL,
            windowContext: snapshot
        )
    }

    /// App identity, window title and page URL only: used when the full
    /// capture is unavailable at stop time.
    static func windowOnlyContext(from snapshot: WindowContextSnapshot, currentActivity: String) -> AppContext {
        AppContext(
            appName: snapshot.appName,
            bundleIdentifier: snapshot.bundleIdentifier,
            windowTitle: snapshot.windowTitle,
            selectedText: nil,
            textBeforeCaret: nil,
            currentActivity: currentActivity,
            documentURL: snapshot.documentURL,
            windowContext: snapshot
        )
    }

    /// How long a page URL from an earlier capture stays usable for the
    /// same app: long enough to cover one dictation session.
    static let documentURLMaxAge: TimeInterval = 600

    /// The page URL from `snapshot` when it was captured from the app with
    /// `bundleID` recently enough; never another app's URL.
    static func documentURL(from snapshot: WindowContextSnapshot?, forBundleID bundleID: String?, now: Date = Date()) -> String? {
        guard let bundleID, let snapshot, snapshot.bundleIdentifier == bundleID,
              now.timeIntervalSince(snapshot.capturedAt) <= documentURLMaxAge else { return nil }
        return snapshot.documentURL
    }

    static func localActivity(
        appName: String?,
        bundleIdentifier: String?,
        selectedText: String?,
        windowTitle: String?
    ) -> String {
        let activeApp = appName ?? "the active application"
        let writingContext = AppWritingContext.classify(
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle
        )
        let selectionHint = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? " Nearby selected text is available as a tone and spelling hint."
            : ""
        return "The user is writing in \(activeApp), treated as \(writingContext.label).\(selectionHint)"
    }
}
