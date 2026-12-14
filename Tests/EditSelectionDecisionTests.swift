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

    private static func testPendingDecisionResolvedFromSessionContext() {
        func session(_ text: String?, known: Bool) -> WindowContextSnapshot {
            WindowContextSnapshot(appName: "Notes", bundleIdentifier: "com.example.notes", processIdentifier: 42,
                                  selectedText: text, selectionKnown: known)
        }
        expect(EditSelectionDecision.resolvePending(automatic: true, session: session("draft", known: true)) == .command(selectedText: "draft"),
               "The session capture found the selection")
        expect(EditSelectionDecision.resolvePending(automatic: true, session: session(nil, known: true)) == .dictation,
               "Automatic style with nothing selected is dictation")
        expect(EditSelectionDecision.resolvePending(automatic: false, session: session(nil, known: true)) == .needsSelection,
               "Manual style with nothing selected asks for a selection")
        expect(EditSelectionDecision.resolvePending(automatic: true, session: session(nil, known: false)) == .unknown,
               "Still unreadable stays unknown")
        expect(EditSelectionDecision.resolvePending(automatic: false, session: nil) == .unknown, "No session capture")

        // The messages must not read as network errors to the error formatter.
        for error in [EditSelectionError.unreadable, EditSelectionError.noSelection] {
            let text = error.localizedDescription.lowercased()
            expect(!text.contains("timed out") && !text.contains("timeout") && !text.contains("network"), "Message: \(text)")
        }
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !condition {
            fatalError("\(file):\(line): \(message)")
        }
    }
}
