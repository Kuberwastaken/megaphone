import Foundation

/// Capture entry points, all served by `WindowContextProvider`: the
/// Accessibility reads run on its queue, never on the caller's thread.
extension AppContextService {
    /// How long a page URL from an earlier capture stays usable for the
    /// same app: long enough to cover one dictation session.
    static let documentURLMaxAge: TimeInterval = 600

    /// Selection and window for the hotkey. Waits at most ~180 ms for the
    /// provider and otherwise returns the app's identity alone.
    func collectSelectionSnapshot() -> AppSelectionSnapshot {
        Self.selectionSnapshot(from: WindowContextProvider.shared.captureWaiting(.hotkey))
    }

    func collectContext() async -> AppContext {
        Self.appContext(from: await WindowContextProvider.shared.capture(.full))
    }

    /// Identity, window title and page URL, for when the full capture is
    /// unavailable. Bounded like `collectSelectionSnapshot`.
    func windowOnlyContext(currentActivity: String) -> AppContext {
        Self.windowOnlyContext(
            from: WindowContextProvider.shared.captureWaiting(.window),
            currentActivity: currentActivity
        )
    }

    /// Selects `text` only when it is still immediately before the caret in
    /// the focused editable element. This makes follow-up edits safe: if the
    /// user moved the caret or changed the content, Megaphone leaves it alone.
    func selectTextImmediatelyBeforeCaret(matching text: String) -> Bool {
        WindowContextProvider.shared.selectTextImmediatelyBeforeCaret(matching: text)
    }

    /// The page URL from the most recent capture of the app with
    /// `bundleID`, without reading the screen again.
    static func recentDocumentURL(forBundleID bundleID: String?) -> String? {
        guard let bundleID,
              let snapshot = WindowContextProvider.shared.latestSnapshot(maxAge: documentURLMaxAge),
              snapshot.bundleIdentifier == bundleID else { return nil }
        return snapshot.documentURL
    }
}
