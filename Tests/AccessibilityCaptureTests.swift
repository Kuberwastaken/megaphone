import Foundation

/// Drives `AccessibilityCapture` with a fake Accessibility backend whose
/// clock advances by each read's cost, so timeouts and deadlines can be
/// tested without a real app.
enum AccessibilityCaptureTests {
    static func run() {
        testResponsiveAppReadsEverything()
        testHungAppCostsOneTimeout()
        testFastFailureDoesNotStopTheCapture()
        testDeadlineStopsTheCapture()
        testWindowFallbacks()
        testSelectionIsReadFirst()
        testSlowSelectionGetsTheWholeBudget()
        testSlowLaterReadKeepsTheSelection()
        testHungSelectionIsUnknown()
        testFastFailureMeansNoSelectionNotUnknown()
        testLiveErrorMapping()
        testBackgroundPolicyWaitsForSlowReads()
        testSelectionChangeWhenTextIsStillBeforeCaret()
        testSelectionChangeSkippedWhenGateCancelled()
        testSelectionChangeSkipsValueReadWithExistingSelection()
        testSelectionChangeToleratesSlowReads()
        testTimedOutSelectionChangeIsConfirmedByReading()
        testFocusedFieldReportsRoleAndWholeText()
        testPendingWaits()
        testCommitGate()
    }

    // MARK: Fake backend

    final class FakeAX: AccessibilityBackend {
        struct Answer {
            var outcome: AXReadOutcome<Int>
            var cost: TimeInterval
        }

        var clock: TimeInterval = 1_000
        var answers: [String: Answer] = [:]
        var log: [String] = []
        /// How long a selection change takes, and whether the app applies
        /// it even when that is longer than the timeout.
        var writeCost: TimeInterval = 0.001
        var writeAppliesLate = false
        var writes: [(element: Int, location: Int, length: Int)] = []
        /// Per-key costs used one per read before falling back to `answers`.
        var costSequence: [String: [TimeInterval]] = [:]
        /// Real time a read blocks the calling thread, to hold up a queue.
        var realDelay: [String: TimeInterval] = [:]

        func answer(_ element: Int, _ attribute: String, _ value: AXAttributeValue<Int>, cost: TimeInterval = 0.0005) {
            answers["\(element).\(attribute)"] = Answer(outcome: .value(value), cost: cost)
        }

        func fail(_ element: Int, _ attribute: String, cost: TimeInterval) {
            answers["\(element).\(attribute)"] = Answer(outcome: .failed, cost: cost)
        }

        func now() -> TimeInterval { clock }

        func read(_ attribute: String, of element: Int, timeout: Float) -> AXReadOutcome<Int> {
            let key = "\(element).\(attribute)"
            log.append(key)
            if let delay = realDelay[key] { Thread.sleep(forTimeInterval: delay) }
            var answer = answers[key] ?? Answer(outcome: .absent, cost: 0.0005)
            if var sequence = costSequence[key], !sequence.isEmpty {
                answer.cost = sequence.removeFirst()
                costSequence[key] = sequence
            }
            if answer.cost > TimeInterval(timeout) {
                clock += TimeInterval(timeout)
                return .failed
            }
            clock += answer.cost
            return answer.outcome
        }

        func setSelectedRange(location: Int, length: Int, of element: Int, timeout: Float) -> AXWriteOutcome {
            log.append("\(element).set(\(location),\(length))")
            if writeCost > TimeInterval(timeout) {
                clock += TimeInterval(timeout)
                if writeAppliesLate { apply(element, location, length) }
                return .failed
            }
            clock += writeCost
            apply(element, location, length)
            return .success
        }

        private func apply(_ element: Int, _ location: Int, _ length: Int) {
            writes.append((element, location, length))
            answer(element, "AXSelectedTextRange", .range(location: location, length: length))
        }

        func isSame(_ lhs: Int, _ rhs: Int) -> Bool { lhs == rhs }
    }

    private static let app = 1
    private static let window = 2
    private static let field = 3

    /// A browser window with a focused text field holding "Hello world. "
    /// and the caret at the end.
    static func responsiveBrowser() -> FakeAX {
        let fake = FakeAX()
        fake.answer(app, "AXFocusedWindow", .element(window))
        fake.answer(window, "AXTitle", .string("Quarterly plan - Google Chrome"))
        fake.answer(window, "AXDocument", .url("https://example.com/plan"))
        fake.answer(app, "AXFocusedUIElement", .element(field))
        fake.answer(field, "AXSelectedText", .string("plan"))
        fake.answer(field, "AXSelectedTextRange", .range(location: 13, length: 0))
        fake.answer(field, "AXRole", .string("AXTextArea"))
        fake.answer(field, "AXValue", .string("Hello world. "))
        return fake
    }

    private static func capture(_ fake: FakeAX, _ fields: WindowContextFields = .full, policy: CapturePolicy = .synchronous) -> CaptureResult {
        AccessibilityCapture(backend: fake).capture(app: app, fields: fields, isBrowser: true, policy: policy)
    }

    // MARK: Capture

    private static func testResponsiveAppReadsEverything() {
        let fake = responsiveBrowser()
        let result = capture(fake)
        expect(result.complete, "A responsive app gives a complete capture")
        expectEqual(result.windowTitle, "Quarterly plan - Google Chrome")
        expectEqual(result.documentURL, "https://example.com/plan")
        expectEqual(result.selectedText, "plan")
        expectEqual(result.textBeforeCaret, "Hello world. ")
    }

    /// The paste-time check needs to know what kind of element has focus
    /// and, for a text box, everything in it, not just the last few lines.
    private static func testFocusedFieldReportsRoleAndWholeText() {
        var fake = responsiveBrowser()
        let long = String(repeating: "word ", count: 200)
        fake.answer(field, "AXValue", .string(long))
        fake.answer(field, "AXDescription", .string("Write your prompt"))
        var result = capture(fake, .pasteCheck)
        expectEqual(result.focusedRole, "AXTextArea")
        expectEqual(result.focusedText, long)
        expectEqual(result.focusedLabel, "Write your prompt")
        // The paste check wants the text before the caret too; the box is
        // read once for both, since it can hold a terminal's whole scrollback.
        expectEqual(result.textBeforeCaret, String(long.prefix(13).suffix(CaretText.defaultLimit)))
        expectEqual(fake.log.filter { $0 == "\(field).AXValue" }.count, 1)
        // Some apps put the label in the title instead.
        fake = responsiveBrowser()
        fake.answer(field, "AXTitle", .string("Ask anything"))
        expectEqual(capture(fake, .pasteCheck).focusedLabel, "Ask anything")
        fake = responsiveBrowser()
        fake.answer(field, "AXValue", .string(long))
        // Only asked for by the paste-time check.
        result = capture(fake, .full)
        expectEqual(result.focusedRole, nil)
        expectEqual(result.focusedText, nil)

        // An empty box is readable and empty, which is not the same as unreadable.
        fake = responsiveBrowser()
        fake.answer(field, "AXValue", .string(""))
        expectEqual(capture(fake, .pasteCheck).focusedText, "")

        // Password fields are never read.
        fake = responsiveBrowser()
        fake.answer(field, "AXSubrole", .string("AXSecureTextField"))
        expectEqual(capture(fake, .pasteCheck).focusedText, nil)

        // Something that is not a text box (a web page, a list) is not read.
        fake = responsiveBrowser()
        fake.answer(field, "AXRole", .string("AXWebArea"))
        result = capture(fake, .pasteCheck)
        expectEqual(result.focusedRole, "AXWebArea")
        expectEqual(result.focusedText, nil)

        // A whole document is too much to hold on to.
        fake = responsiveBrowser()
        fake.answer(field, "AXValue", .string(String(repeating: "x", count: CaretText.fieldTextLimit + 1)))
        expectEqual(capture(fake, .pasteCheck).focusedText, nil)
    }

    private static func testHungAppCostsOneTimeout() {
        let fake = responsiveBrowser()
        for key in fake.answers.keys { fake.answers[key]?.cost = 30 }
        let start = fake.clock
        let result = capture(fake)
        expect(!result.complete, "A hung app gives an incomplete capture")
        expect(fake.log.count == 1, "Only one read goes to a hung app; got \(fake.log)")
        expect(fake.clock - start <= CapturePolicy.synchronous.deadline + 0.0001, "Capture stays within its deadline")
    }

    private static func testFastFailureDoesNotStopTheCapture() {
        let fake = responsiveBrowser()
        fake.fail(app, "AXFocusedWindow", cost: 0.001)
        let result = capture(fake)
        expect(!result.complete, "A failed read marks the capture incomplete")
        expectEqual(result.selectedText, "plan")
        expectEqual(result.textBeforeCaret, "Hello world. ")
    }

    private static func testDeadlineStopsTheCapture() {
        let fake = responsiveBrowser()
        for key in fake.answers.keys { fake.answers[key]?.cost = 0.04 }
        let start = fake.clock
        let result = capture(fake)
        expect(!result.complete, "Running out of time marks the capture incomplete")
        expect(fake.clock - start <= CapturePolicy.synchronous.deadline + 0.0001, "Capture stays within its deadline")
    }

    private static func testWindowFallbacks() {
        // The focused "window" is the application itself: use the main window.
        var fake = responsiveBrowser()
        fake.answer(app, "AXFocusedWindow", .element(app))
        fake.answer(app, "AXMainWindow", .element(window))
        expectEqual(capture(fake, .window).windowTitle, "Quarterly plan - Google Chrome")

        // Neither focused nor main window: the first of AXWindows.
        fake = responsiveBrowser()
        fake.answers["\(app).AXFocusedWindow"] = nil
        fake.answer(app, "AXWindows", .elements([window, 9]))
        expectEqual(capture(fake, .window).windowTitle, "Quarterly plan - Google Chrome")
    }

    private static func testSelectionIsReadFirst() {
        let fake = responsiveBrowser()
        _ = capture(fake, .hotkey)
        expect(Array(fake.log.prefix(2)) == ["\(app).AXFocusedUIElement", "\(field).AXSelectedText"],
               "The focused element and its selection come first; got \(fake.log)")
    }

    private static func testSlowSelectionGetsTheWholeBudget() {
        // Each read is slower than the per-read budget but both fit the capture.
        let fake = responsiveBrowser()
        fake.answers["\(app).AXFocusedUIElement"]?.cost = 0.06
        fake.answers["\(field).AXSelectedText"]?.cost = 0.06
        let result = capture(fake, .hotkey)
        expectEqual(result.selectedText, "plan")
        expect(result.selectionKnown, "A slow but answered selection is known")
    }

    private static func testSlowLaterReadKeepsTheSelection() {
        let fake = responsiveBrowser()
        fake.answers["\(window).AXTitle"]?.cost = 30
        let result = capture(fake, .hotkey)
        expectEqual(result.selectedText, "plan")
        expect(result.selectionKnown, "The selection was read before the slow title")
        expect(!result.complete, "The title timed out")
    }

    private static func testHungSelectionIsUnknown() {
        let fake = responsiveBrowser()
        fake.answers["\(app).AXFocusedUIElement"]?.cost = 30
        let result = capture(fake, .hotkey)
        expect(result.selectedText == nil && !result.selectionKnown, "A selection that never answered is unknown, not empty")

        let empty = responsiveBrowser()
        empty.answers["\(field).AXSelectedText"] = nil
        let none = capture(empty, .hotkey)
        expect(none.selectedText == nil && none.selectionKnown, "An answered empty selection is known")
    }

    private static func testFastFailureMeansNoSelectionNotUnknown() {
        // Apps that fail Accessibility reads at once (still launching, no
        // Accessibility server, many Electron and Java apps) cannot report a
        // selection: that is "nothing selected", the way main treated it.
        let failing = responsiveBrowser()
        failing.fail(app, "AXFocusedUIElement", cost: 0.001)
        failing.fail(app, "AXSelectedText", cost: 0.001)
        let result = capture(failing, .hotkey)
        expect(result.selectedText == nil && result.selectionKnown, "A fast failure is a known empty selection")
        expect(!result.complete, "The capture still reports the failure")

        let disabled = responsiveBrowser()
        disabled.answers["\(app).AXFocusedUIElement"] = FakeAX.Answer(outcome: .disabled, cost: 0.001)
        let off = capture(disabled, .hotkey)
        expect(off.selectedText == nil && off.selectionKnown, "Accessibility not implemented is a known empty selection")

        let selectionFails = responsiveBrowser()
        selectionFails.fail(field, "AXSelectedText", cost: 0.001)
        selectionFails.fail(app, "AXSelectedText", cost: 0.001)
        expect(capture(selectionFails, .hotkey).selectionKnown, "A selected-text read that fails fast is known")

        // Only running out of time makes it unknown.
        let slow = responsiveBrowser()
        slow.fail(field, "AXSelectedText", cost: 30)
        expect(!capture(slow, .hotkey).selectionKnown, "A selection read that times out is unknown")
    }

    private static func testLiveErrorMapping() {
        expect(AXErrorMapping.readOutcomeKind(.noValue) == .absent, "No value is an answer")
        expect(AXErrorMapping.readOutcomeKind(.attributeUnsupported) == .absent, "Unsupported is an answer")
        expect(AXErrorMapping.readOutcomeKind(.parameterizedAttributeUnsupported) == .absent, "Unsupported is an answer")
        expect(AXErrorMapping.readOutcomeKind(.apiDisabled) == .disabled, "API disabled")
        expect(AXErrorMapping.readOutcomeKind(.notImplemented) == .disabled, "Not implemented")
        // Timed out and failed-fast share one code; the reader tells them
        // apart by elapsed time (see the fake-backend tests).
        expect(AXErrorMapping.readOutcomeKind(.cannotComplete) == .failed, "Cannot complete")
        expect(AXErrorMapping.readOutcomeKind(.invalidUIElement) == .failed, "Element gone")
        expect(AXErrorMapping.readOutcomeKind(.failure) == .failed, "Generic failure")
        expect(AXErrorMapping.writeOutcome(.success) == .success, "Write success")
        expect(AXErrorMapping.writeOutcome(.apiDisabled) == .disabled, "Write disabled")
        expect(AXErrorMapping.writeOutcome(.cannotComplete) == .failed, "Write timed out")
    }

    private static func testBackgroundPolicyWaitsForSlowReads() {
        let fake = responsiveBrowser()
        for key in fake.answers.keys { fake.answers[key]?.cost = 0.12 }
        let result = capture(fake, .full, policy: .background)
        expect(result.complete, "The session capture is not held to the hotkey's 150 ms")
        expectEqual(result.textBeforeCaret, "Hello world. ")
        expectEqual(result.windowTitle, "Quarterly plan - Google Chrome")
    }

    // MARK: Selection change

    private static func select(_ fake: FakeAX, _ text: String, gate: CommitGate = CommitGate()) -> Bool {
        AccessibilityCapture(backend: fake).selectTextBeforeCaret(app: app, matching: text, gate: gate, policy: .standard)
    }

    private static func testSelectionChangeWhenTextIsStillBeforeCaret() {
        let fake = responsiveBrowser()
        expect(select(fake, "world."), "Text before the caret is selected")
        expect(fake.writes.count == 1 && fake.writes[0].location == 6 && fake.writes[0].length == 7, "Selects the text and the space after it")

        let moved = responsiveBrowser()
        expect(!select(moved, "planet."), "Changed text is left alone")
        expect(moved.writes.isEmpty, "Nothing is written when the text changed")
    }

    private static func testSelectionChangeSkippedWhenGateCancelled() {
        let fake = responsiveBrowser()
        let gate = CommitGate()
        expect(gate.cancel(), "Cancelling before the change starts succeeds")
        expect(!select(fake, "world.", gate: gate), "A cancelled change reports failure")
        expect(fake.writes.isEmpty, "A cancelled change writes nothing")
    }

    private static func testSelectionChangeSkipsValueReadWithExistingSelection() {
        let fake = responsiveBrowser()
        fake.answer(field, "AXSelectedTextRange", .range(location: 6, length: 6))
        expect(!select(fake, "world."), "An existing selection is left alone")
        expect(!fake.log.contains("\(field).AXValue"), "The document is not read when a selection exists")
    }

    private static func testSelectionChangeToleratesSlowReads() {
        // The user is already waiting on the edit; a slow app still gets it.
        let fake = responsiveBrowser()
        for key in fake.answers.keys { fake.answers[key]?.cost = 0.3 }
        expect(select(fake, "world."), "Slow reads still lead to the selection")
        expect(fake.writes.count == 1, "The selection is applied once")
    }

    private static func testTimedOutSelectionChangeIsConfirmedByReading() {
        // The app applies the change after our timeout: reading the range back
        // tells us it did, so the caller replaces instead of appending.
        let late = responsiveBrowser()
        late.writeCost = 5
        late.writeAppliesLate = true
        expect(select(late, "world."), "A change applied after the timeout counts")

        let lost = responsiveBrowser()
        lost.writeCost = 5
        lost.writeAppliesLate = false
        expect(!select(lost, "world."), "A change that did not land reports failure")
        expect(lost.log.filter { $0.hasSuffix("AXSelectedTextRange") }.count == 2, "The range is read back once after the timeout")
    }

    // MARK: Pending and CommitGate

    private static func testPendingWaits() {
        let pending = Pending<Int>()
        expect(pending.wait(timeout: 0.01) == nil, "Nothing yet")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { pending.finish(7) }
        expect(pending.wait(timeout: 2) == 7, "Waiting again picks up a late value")
        expect(pending.wait(timeout: 0) == 7, "Later waits see the value too")
    }

    private static func testCommitGate() {
        let gate = CommitGate()
        expect(gate.commit(), "Commit before any cancel")
        expect(!gate.cancel(), "Too late to cancel a committed change")
        expect(gate.commit(), "Committing again is harmless")

        let cancelled = CommitGate()
        expect(cancelled.cancel(), "Cancel before commit")
        expect(!cancelled.commit(), "A cancelled change must not start")
    }

    // MARK: Helpers

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #file, line: UInt = #line) {
        expect(actual == expected, "Expected \(expected), got \(actual)", file: file, line: line)
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !condition {
            fatalError("\(file):\(line): \(message)")
        }
    }
}
