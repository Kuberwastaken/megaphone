import Foundation

/// Capture entry points, all served by `WindowContextProvider`: the
/// Accessibility reads run on its queue, never on the caller's thread.
extension AppContextService {
    /// Selection and window for the hotkey. Waits at most ~180 ms for the
    /// provider (~530 ms for a `retry`) and otherwise returns a snapshot
    /// whose `complete` is false: the selection is unknown.
    func collectSelectionSnapshot(retry: Bool = false) -> AppSelectionSnapshot {
        Self.selectionSnapshot(from: WindowContextProvider.shared.captureWaiting(
            .hotkey,
            policy: retry ? .synchronousRetry : .synchronous
        ))
    }

    /// The session's context, read off the hotkey path with a generous
    /// budget and retried once if incomplete.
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

    /// What a paste made now would land in: the frontmost app, its page or
    /// foreground program, which element has focus and what it holds.
    /// Bounded like `collectSelectionSnapshot`.
    func pasteDestination() -> WindowContextSnapshot {
        WindowContextProvider.shared.captureWaiting(.pasteCheck)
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
        documentURL(from: WindowContextProvider.shared.latestSnapshot(maxAge: documentURLMaxAge), forBundleID: bundleID)
    }
}
