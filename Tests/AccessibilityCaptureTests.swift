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
        testSelectionChangeWhenTextIsStillBeforeCaret()
        testSelectionChangeSkippedWhenGateCancelled()
        testSelectionChangeSkipsValueReadWithExistingSelection()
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

        func answer(_ element: Int, _ attribute: String, _ value: AXAttributeValue<Int>, cost: TimeInterval = 0.0005) {
            answers["\(element).\(attribute)"] = Answer(outcome: .value(value), cost: cost)
        }

        func fail(_ element: Int, _ attribute: String, cost: TimeInterval) {
            answers["\(element).\(attribute)"] = Answer(outcome: .failed, cost: cost)
        }

        func now() -> TimeInterval { clock }

        func read(_ attribute: String, of element: Int, timeout: Float) -> AXReadOutcome<Int> {
            log.append("\(element).\(attribute)")
            let answer = answers["\(element).\(attribute)"] ?? Answer(outcome: .absent, cost: 0.0005)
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
    private static func responsiveBrowser() -> FakeAX {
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

    // MARK: Selection change

    private static func select(_ fake: FakeAX, _ text: String, gate: CommitGate = CommitGate()) -> Bool {
        AccessibilityCapture(backend: fake).selectTextBeforeCaret(app: app, matching: text, gate: gate, policy: .synchronous)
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
