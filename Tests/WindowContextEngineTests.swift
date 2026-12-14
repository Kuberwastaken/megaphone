import Foundation

/// The provider's queue hand-off, waiting and retry, driven through the
/// fake Accessibility backend.
enum WindowContextEngineTests {
    typealias FakeAX = AccessibilityCaptureTests.FakeAX

    static func run() {
        testQueueHandOff()
        testSynchronousCallerStopsWaitingOnABusyQueue()
        testCaptureRetriesOnlyWhenIncomplete()
        testCaptureRetryKeepsAKnownSelection()
        testUntrustedCaptureKnowsNothing()
        testFillingFromAnEarlierRead()
        testSelectionChangeThroughTheQueue()
    }

    private static let browser = CaptureTarget(pid: 501, name: "Browser", bundleIdentifier: "com.google.Chrome")

    private static func engine(_ fake: FakeAX, trusted: Bool = true) -> WindowContextEngine<FakeAX> {
        WindowContextEngine(
            backend: fake,
            queue: DispatchQueue(label: "test.window-context"),
            isTrusted: { trusted },
            makeElement: { _ in 1 },
            terminalHint: { _, _ in nil }
        )
    }

    /// Runs an async call to completion on a background thread.
    private static func blocking<T>(_ work: @escaping @Sendable () async -> T) -> T {
        let pending = Pending<T>()
        Task.detached { pending.finish(await work()) }
        return pending.wait(timeout: 10)!
    }

    private static func testQueueHandOff() {
        let fake = FakeAX.responsive()
        let engine = engine(fake)
        let snapshot = engine.captureWaiting(browser, fields: .hotkey, policy: .synchronous)
        expect(snapshot.complete && snapshot.selectionKnown, "A responsive app answers in time")
        expectEqual(snapshot.selectedText, "plan")
        expectEqual(snapshot.windowTitle, "Quarterly plan - Google Chrome")
        expectEqual(snapshot.pageTitle, "Quarterly plan")
        expectEqual(snapshot.processIdentifier, 501)
        expectEqual(engine.latestSnapshot(forProcess: 501, maxAge: 60)?.selectedText, "plan")
        expect(engine.latestSnapshot(forProcess: 502, maxAge: 60) == nil, "Another app's snapshot is not returned")
    }

    private static func testSynchronousCallerStopsWaitingOnABusyQueue() {
        let fake = FakeAX.responsive()
        let engine = engine(fake)
        _ = engine.captureWaiting(browser, fields: .hotkey, policy: .synchronous)
        // The queue is now held up for real time by a slow read.
        fake.realDelay["1.AXFocusedUIElement"] = 0.6
        let start = Date()
        let partial = engine.captureWaiting(browser, fields: .hotkey, policy: .synchronous)
        let waited = Date().timeIntervalSince(start)
        expect(waited < 0.4, "The caller stops waiting near the deadline; waited \(waited)s")
        expect(!partial.complete && !partial.selectionKnown, "A partial snapshot says it is partial")
        expect(partial.selectedText == nil, "No selection is guessed")
        expectEqual(partial.windowTitle, "Quarterly plan - Google Chrome")
        expectEqual(partial.appName, "Browser")
        Thread.sleep(forTimeInterval: 0.8) // let the queued read finish
    }

    private static func testCaptureRetriesOnlyWhenIncomplete() {
        let fake = FakeAX.responsive()
        let engine = engine(fake)
        let complete = blocking { await engine.capture(browser, fields: .full) }
        expect(complete.complete, "A complete first read")
        let firstReads = fake.log.count
        expect(fake.log.filter { $0 == "1.AXFocusedUIElement" }.count == 1, "No second read after a complete one")

        fake.log.removeAll()
        fake.costSequence["2.AXTitle"] = [30]
        let retried = blocking { await engine.capture(browser, fields: .full) }
        expect(fake.log.filter { $0 == "1.AXFocusedUIElement" }.count == 2, "An incomplete read is retried once")
        expect(retried.complete, "The retry succeeded")
        expectEqual(retried.windowTitle, "Quarterly plan - Google Chrome")
        expect(firstReads > 0, "Reads were logged")
    }

    private static func testCaptureRetryKeepsAKnownSelection() {
        let fake = FakeAX.responsive()
        // First read: selection answered, then the title times out.
        // Second read: the selection times out.
        fake.costSequence["2.AXTitle"] = [30]
        fake.costSequence["3.AXSelectedText"] = [0.0005, 30]
        let snapshot = blocking { await engine(fake).capture(browser, fields: .full) }
        expectEqual(snapshot.selectedText, "plan")
        expect(snapshot.selectionKnown, "The first read's known selection is kept")
        expect(!snapshot.complete, "The retry was still incomplete")
    }

    private static func testUntrustedCaptureKnowsNothing() {
        let snapshot = engine(FakeAX.responsive(), trusted: false).captureWaiting(browser, fields: .hotkey, policy: .synchronous)
        expect(!snapshot.complete, "Without Accessibility nothing is read")
        expectEqual(snapshot.appName, "Browser")
    }

    private static func testFillingFromAnEarlierRead() {
        let earlier = WindowContextSnapshot(processIdentifier: 7, windowTitle: "Draft", documentURL: "https://example.com",
                                            selectedText: "plan", textBeforeCaret: "I think", selectionKnown: true)
        let later = WindowContextSnapshot(complete: false, processIdentifier: 7, selectionKnown: false)
        let merged = later.filling(from: earlier)
        expectEqual(merged.windowTitle, "Draft")
        expectEqual(merged.documentURL, "https://example.com")
        expectEqual(merged.textBeforeCaret, "I think")
        expectEqual(merged.selectedText, "plan")
        expect(merged.selectionKnown, "Known selection carried over")

        var newer = later
        newer.selectionKnown = true
        newer.windowTitle = "Draft 2"
        let fresh = newer.filling(from: earlier)
        expect(fresh.selectedText == nil, "A known answer in the later read wins, even when empty")
        expectEqual(fresh.windowTitle, "Draft 2")

        let otherApp = WindowContextSnapshot(processIdentifier: 8, selectionKnown: false)
        expect(otherApp.filling(from: earlier).windowTitle == nil, "Never fills from another app")
    }

    private static func testSelectionChangeThroughTheQueue() {
        let fake = FakeAX.responsive()
        expect(engine(fake).selectTextBeforeCaret(browser, matching: "world."), "Selected through the queue")
        expect(fake.writes.count == 1, "One change")
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #file, line: UInt = #line) {
        expect(actual == expected, "Expected \(expected), got \(actual)", file: file, line: line)
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !condition {
            fatalError("\(file):\(line): \(message)")
        }
    }
}

extension AccessibilityCaptureTests.FakeAX {
    static func responsive() -> AccessibilityCaptureTests.FakeAX { AccessibilityCaptureTests.responsiveBrowser() }
}
