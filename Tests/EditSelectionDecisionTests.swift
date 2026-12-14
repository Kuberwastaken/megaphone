import Foundation

enum EditSelectionDecisionTests {
    static func run() {
        testAutomaticStyle()
        testManualStyle()
        testIncompleteSnapshotNeverDowngradesOrRejects()
        testPendingDecisionResolvedFromSessionContext()
    }

    private static func decide(
        automatic: Bool,
        requested: Bool = false,
        _ text: String?,
        known: Bool = true
    ) -> EditSelectionDecision {
        EditSelectionDecision.decide(automatic: automatic, manualRequested: requested, selectedText: text, selectionKnown: known)
    }

    private static func testAutomaticStyle() {
        expect(decide(automatic: true, "draft text") == .command(selectedText: "draft text"), "A selection means Edit mode")
        expect(decide(automatic: true, " draft text\n") == .command(selectedText: " draft text\n"), "The raw selection is kept")
        expect(decide(automatic: true, nil) == .dictation, "Nothing selected means dictation")
        expect(decide(automatic: true, "  \n") == .dictation, "A blank selection means dictation")
    }

    private static func testManualStyle() {
        expect(decide(automatic: false, requested: false, "draft text") == .dictation, "Without the modifier it is dictation")
        expect(decide(automatic: false, requested: true, "draft text") == .command(selectedText: "draft text"), "Modifier and selection")
        expect(decide(automatic: false, requested: true, nil) == .needsSelection, "Modifier without a selection asks for one")
    }

    private static func testIncompleteSnapshotNeverDowngradesOrRejects() {
        // A snapshot that timed out before the selection answered.
        let unread = AppContextService.selectionSnapshot(from: WindowContextSnapshot(
            complete: false,
            appName: "Notes",
            bundleIdentifier: "com.example.notes",
            processIdentifier: 42,
            selectionKnown: false
        ))
        expect(!unread.complete, "The adapter reports the selection as unread")
        expect(
            EditSelectionDecision.decide(automatic: true, manualRequested: false, selectedText: unread.selectedText, selectionKnown: unread.complete) == .unknown,
            "Automatic style must not fall back to dictation over a selection it could not read"
        )
        expect(
            EditSelectionDecision.decide(automatic: false, manualRequested: true, selectedText: unread.selectedText, selectionKnown: unread.complete) == .unknown,
            "Manual style must not ask the user to select text they may already have selected"
        )
        // Without the modifier the user asked for dictation; the selection does not matter.
        expect(
            EditSelectionDecision.decide(automatic: false, manualRequested: false, selectedText: nil, selectionKnown: false) == .dictation,
            "Manual style without the modifier stays dictation"
        )
    }

    /// Runs the pending decision, counting stop-time re-reads.
    private static func resolve(
        automatic: Bool = true,
        transcript: String = "make this shorter",
        session: SelectionReading?,
        stop: SelectionReading? = nil,
        rereads: inout Int
    ) -> PendingEditResolution {
        var count = 0
        let result = EditSelectionDecision.resolvePending(
            automatic: automatic,
            transcriptIsEmpty: transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            session: session,
            stopReread: { count += 1; return stop }
        )
        rereads = count
        return result
    }

    private static func testPendingDecisionResolvedFromSessionContext() {
        var rereads = 0
        let known = SelectionReading(text: "draft", known: true)
        let empty = SelectionReading(text: nil, known: true)
        let unknown = SelectionReading(text: nil, known: false)

        // The session capture answered: no stop-time read.
        expect(resolve(session: known, rereads: &rereads) == .command(selectedText: "draft") && rereads == 0, "Session found the selection")
        expect(resolve(session: empty, rereads: &rereads) == .dictation && rereads == 0, "Automatic, nothing selected: dictation")
        expect(resolve(automatic: false, session: empty, rereads: &rereads) == .needsSelection, "Manual, nothing selected: ask for a selection")

        // The session capture didn't answer: one bounded read at stop.
        expect(resolve(session: unknown, stop: known, rereads: &rereads) == .command(selectedText: "draft") && rereads == 1,
               "A slow app that recovered while the user spoke is read again at stop")
        expect(resolve(session: nil, stop: empty, rereads: &rereads) == .dictation && rereads == 1,
               "No session capture (stop-time fallback): read at stop")

        // Still unknown at the end: paste as dictation, exactly what main
        // does with an app that cannot report a selection. Never dropped.
        expect(resolve(session: unknown, stop: unknown, rereads: &rereads) == .dictation, "Unknown degrades to dictation")
        expect(resolve(session: unknown, stop: nil, rereads: &rereads) == .dictation, "Unknown degrades to dictation")
        expect(resolve(automatic: false, session: unknown, stop: unknown, rereads: &rereads) == .dictation,
               "Manual style also pastes rather than dropping the dictation")

        // Nothing was said (accidental tap, empty recording): no reads, and
        // the quiet discard still runs because this is plain dictation.
        expect(resolve(transcript: "  ", session: unknown, stop: known, rereads: &rereads) == .dictation && rereads == 0,
               "Empty transcript resolves without reading")

        // A pending session prepared for Edit mode must drop that session
        // when it turns out to be dictation.
        expect(PendingEditResolution.dictation.discardsPreparedEditSession, "Dictation discards the Edit session")
        expect(!PendingEditResolution.command(selectedText: "x").discardsPreparedEditSession, "Edit keeps it")

        // The one remaining error keeps the words for the history entry and
        // must not read as a network error to the error formatter.
        let error = EditSelectionError.noSelection(rawTranscript: "make this shorter")
        expect(error.rawTranscript == "make this shorter", "The raw transcript travels with the error")
        let text = error.localizedDescription.lowercased()
        expect(!text.contains("timed out") && !text.contains("timeout") && !text.contains("network"), "Message: \(text)")
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !condition {
            fatalError("\(file):\(line): \(message)")
        }
    }
}
