import Foundation

enum StreamingSmartCleanupTests {
    static func run() {
        testTranslationsAreNotStreamed()
        testPartsAreCleanedInOrderOneAtATime()
        testEachPartContinuesTheOneBeforeIt()
        testNothingIsCleanedBeforeTheContextArrives()
        testAFailedPartFallsBackToItsBasicText()
        testAPartTooLongForTheBudgetFallsBackAndStreamingContinues()
        testAModelThatIsNotKeepingUpStopsStreaming()
        testATimeoutStopsStreaming()
        testAnUnavailableModelProducesNoParts()
        testAWakePhraseDisablesStreaming()
        testCancellingStopsTheModelWork()
        testFinishWaitsOnlyBrieflyForAPartInFlight()
        testFinishWaitsForAPartThatIsAboutToComplete()
        testFinishDoesNotWaitForAPartThatCannotFinishInTime()
        testTheKillSwitchReadsAnyFalseValue()
        testIdentityCleanupThroughTheCoordinatorReassemblesTheTranscript()
        testASessionIsPrewarmedBeforeEachPartIsNeeded()
        testPartsKeepTheirOwnBudgetPerDictation()
        testATimeoutWhileSpeakingOnlyStopsThatDictation()
        testADictationSingleShotCanHandleIsNeverStreamed()
        testNoPartStartsFromTextArrivingAtRelease()
    }

    private static func testADictationSingleShotCanHandleIsNeverStreamed() {
        // Up to about 900 characters the release path cleans the whole
        // dictation at once, as it always has; streaming stays out of it.
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, operations: operations(recorder: recorder))
        coordinator.provide(context: context)
        let opening = dictation(sentenceCount: 10)
        expect(opening.count < StreamingSmartCleanup.defaultMinimumToStream, "fixture stays under the threshold (\(opening.count))")
        feed(opening, to: coordinator)
        sleep(milliseconds: 150)
        expectEqual(await_ { await recorder.events }, [], "nothing is prewarmed or cleaned below the threshold")
        feed(" " + dictation(sentenceCount: 12), to: coordinator)
        expect(await_ { await eventually { await coordinator.partsSoFar.count >= 1 } }, "parts start once the dictation outgrows it")
        coordinator.cancel()
    }

    private static func testNoPartStartsFromTextArrivingAtRelease() {
        // Text the recogniser finalises while release is committing must
        // not start a part the release would then have to wait for.
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder, delay: .seconds(5)))
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 3), to: coordinator)
        sleep(milliseconds: 50)
        coordinator.stopStartingParts()
        feed(" " + dictation(sentenceCount: 20), to: coordinator)
        sleep(milliseconds: 150)
        expectEqual(await_ { await recorder.inputs.count }, 0, "no part starts after release")
        let started = Date()
        let result = await_ { await coordinator.finish(waitingAtMost: 1.5) }
        expect(result == nil, "nothing was streamed")
        expect(Date().timeIntervalSince(started) < 0.3, "and release does not wait")
    }

    // MARK: - Fixtures

    private static let sentences = [
        "The quarterly planning document needs a section on hiring for the support team.",
        "We agreed to move the launch review to the second week of next month.",
        "Please make sure the onboarding checklist covers laptop setup and account access.",
        "The vendor sent a revised quote that is about 3.5 percent lower than last year.",
        "I think the dashboard should show weekly active users instead of daily numbers.",
        "Let's keep the meeting short and focus on the three open questions from Tuesday.",
        "The design team wants feedback on the new settings screen by Friday afternoon.",
        "Remember to update the release notes once the translation fixes are merged.",
    ]

    private static func dictation(sentenceCount: Int, opening: String? = nil) -> String {
        let body = (0..<sentenceCount).map { sentences[$0 % sentences.count] }
        return ([opening].compactMap { $0 } + body).joined(separator: " ")
    }

    private static let context = AppContext(
        appName: "Notes",
        bundleIdentifier: "com.apple.Notes",
        windowTitle: "Plan",
        selectedText: nil,
        textBeforeCaret: "Notes from today.",
        currentActivity: "Editing a note."
    )

    /// Records what the fake model was asked and how many requests ran at once.
    private actor Recorder {
        private(set) var inputs: [String] = []
        private(set) var textsBeforeCaret: [String?] = []
        private(set) var running = 0
        private(set) var mostRunningAtOnce = 0
        private(set) var cancellations = 0
        private(set) var events: [String] = []

        func prepared() {
            events.append("prepare")
        }

        func began(_ input: String, before: String?) {
            events.append("smart")
            inputs.append(input)
            textsBeforeCaret.append(before)
            running += 1
            mostRunningAtOnce = max(mostRunningAtOnce, running)
        }

        func ended(cancelled: Bool) {
            running -= 1
            if cancelled { cancellations += 1 }
        }
    }

    /// A fake model: brackets its input after `delay`, or returns `override`
    /// for the given (zero-based) request.
    private static func operations(
        recorder: Recorder,
        available: Bool = true,
        delay: Duration = .milliseconds(5),
        attempts: @escaping @Sendable (_ index: Int, _ input: String) -> SmartCleanupAttempt? = { _, _ in nil }
    ) -> StreamingSmartCleanup.Operations {
        StreamingSmartCleanup.Operations(
            isAvailable: { available },
            prepareSession: { await recorder.prepared() },
            basicCleanup: { raw, _ in "basic(" + raw.trimmingCharacters(in: .whitespacesAndNewlines) + ")" },
            smartCleanup: { input, _, before, _ in
                await recorder.began(input, before: before)
                let index = await recorder.inputs.count - 1
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    await recorder.ended(cancelled: true)
                    return .failed(reason: "cancelled", kind: .cancelled)
                }
                await recorder.ended(cancelled: false)
                return attempts(index, input) ?? .cleaned(text: "smart(" + input + ")", prompt: "prompt \(index)", elapsed: 0.01)
            }
        )
    }

    private static func feed(_ text: String, to coordinator: StreamingSmartCleanup, pieceSize: Int = 23) {
        var rest = Substring(text)
        while !rest.isEmpty {
            let piece = rest.prefix(pieceSize)
            rest = rest.dropFirst(piece.count)
            coordinator.receive(String(piece))
        }
    }

    // MARK: - Tests

    private static func testPartsAreCleanedInOrderOneAtATime() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder, delay: .milliseconds(30)))
        coordinator.provide(context: context)
        let text = dictation(sentenceCount: 30)
        feed(text, to: coordinator)
        let result = await_ { await eventuallyFinish(coordinator, partsAtLeast: 4) }
        guard let result else { fail("expected streamed parts") }

        // Where each cut falls depends on how much text had arrived when the
        // previous part finished; what never varies is that the parts are
        // the text's opening, in order, each ending a sentence.
        expect(text.hasPrefix(result.parts.map(\.raw).joined()), "parts are an exact prefix of the text, in order")
        for part in result.parts {
            expect(part.raw.hasSuffix("."), "each part ends a sentence: \(part.raw)")
            expect(part.raw.count >= SmartCleanupChunker.shortestChunk, "each part is a full chunk")
        }
        for part in result.parts {
            expect(part.cleanedByModel, "every part was cleaned by the model")
            expectEqual(part.output, "smart(basic(" + part.raw.trimmingCharacters(in: .whitespacesAndNewlines) + "))",
                        "each part is the model's cleanup of its basic text")
        }
        expectEqual(await_ { await recorder.mostRunningAtOnce }, 1, "one model request at a time")
    }

    private static func testEachPartContinuesTheOneBeforeIt() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder))
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 30), to: coordinator)
        guard let result = await_({ await eventuallyFinish(coordinator, partsAtLeast: 3) }) else { fail("expected parts") }
        let befores = await_ { await recorder.textsBeforeCaret }
        expectEqual(befores.first ?? "first", nil, "the first part has no previous part (it continues the caret text)")
        for index in 1..<min(befores.count, result.parts.count) {
            expectEqual(befores[index], result.parts[index - 1].output, "part \(index) continues the cleaned part before it")
        }
        expectEqual(result.partBeforeTail, result.parts.last?.output, "the tail continues the last part")
    }

    private static func testNothingIsCleanedBeforeTheContextArrives() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder))
        feed(dictation(sentenceCount: 30), to: coordinator)
        sleep(milliseconds: 150)
        expectEqual(await_ { await coordinator.partsSoFar.count }, 0, "no part is cleaned without the app context")
        expectEqual(await_ { await recorder.inputs.count }, 0, "the model is not asked without the app context")
        coordinator.provide(context: context)
        expect(await_ { await eventually { await coordinator.partsSoFar.count >= 2 } }, "parts are cleaned once the context arrives")
        coordinator.cancel()
    }

    private static func testAFailedPartFallsBackToItsBasicText() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder) { index, _ in
            index == 1 ? .failed(reason: "rejected", kind: .rejected) : nil
        })
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 30), to: coordinator)
        guard let result = await_({ await eventuallyFinish(coordinator, partsAtLeast: 3) }) else { fail("expected parts") }
        let second = result.parts[1]
        expect(!second.cleanedByModel, "the rejected part is marked as basic")
        expectEqual(second.output, "basic(" + second.raw.trimmingCharacters(in: .whitespacesAndNewlines) + ")",
                    "the rejected part keeps its own basic text, never nothing")
        expect(result.parts[2].cleanedByModel, "a rejected output does not stop streaming")
    }

    private static func testAPartTooLongForTheBudgetFallsBackAndStreamingContinues() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder) { index, _ in
            index == 0 ? .skipped(.tooLongToFinishInTime) : nil
        })
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 30), to: coordinator)
        guard let result = await_({ await eventuallyFinish(coordinator, partsAtLeast: 2) }) else { fail("expected parts") }
        expect(!result.parts[0].cleanedByModel, "the skipped part is basic")
        expect(result.parts[1].cleanedByModel, "streaming continues after a part that was merely too long")
    }

    private static func testAModelThatIsNotKeepingUpStopsStreaming() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder) { _, _ in
            .skipped(.modelIsNotKeepingUp)
        })
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 30), to: coordinator)
        expect(await_ { await eventually { await coordinator.partsSoFar.count == 1 } }, "the first part completes")
        feed(dictation(sentenceCount: 20), to: coordinator)
        sleep(milliseconds: 150)
        expectEqual(await_ { await recorder.inputs.count }, 1, "no more model requests once it is not keeping up")
        let result = await_ { await coordinator.finish(waitingAtMost: 1) }
        expectEqual(result?.parts.count, 1, "the work already done is kept")
        expect(result?.parts.first?.cleanedByModel == false, "and the part the model skipped is basic")
    }

    private static func testATimeoutStopsStreaming() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder) { _, _ in
            .failed(reason: "timed out", kind: .timedOut)
        })
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 40), to: coordinator)
        sleep(milliseconds: 200)
        expectEqual(await_ { await recorder.inputs.count }, 1, "no more model requests after a timeout")
        coordinator.cancel()
    }

    private static func testAnUnavailableModelProducesNoParts() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder, available: false))
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 30), to: coordinator)
        sleep(milliseconds: 150)
        expectEqual(await_ { await recorder.inputs.count }, 0, "the model is never asked")
        expect(await_ { await coordinator.finish(waitingAtMost: 1) } == nil, "and nothing is streamed")
    }

    private static func testAWakePhraseDisablesStreaming() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(
            wakePhrases: .init(plainMegaphoneEnabled: false), minimumToStream: 0,
            operations: operations(recorder: recorder)
        )
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 30, opening: "Hey Megaphone, turn this into a summary."), to: coordinator)
        sleep(milliseconds: 150)
        expectEqual(await_ { await recorder.inputs.count }, 0, "a wake command is never cleaned as dictation")
        expect(await_ { await coordinator.finish(waitingAtMost: 1) } == nil, "and nothing is streamed")

        // With wake commands off the same words are ordinary dictation.
        let plain = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: Recorder()))
        plain.provide(context: context)
        feed(dictation(sentenceCount: 30, opening: "Hey Megaphone, turn this into a summary."), to: plain)
        expect(await_ { await eventually { await plain.partsSoFar.count >= 1 } }, "wake commands off: streamed as dictation")
        plain.cancel()
    }

    private static func testCancellingStopsTheModelWork() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder, delay: .seconds(5)))
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 12), to: coordinator)
        expect(await_ { await eventually { await recorder.inputs.count == 1 } }, "a part is in flight")
        coordinator.cancel()
        expect(await_ { await eventually { await recorder.cancellations == 1 } }, "the in-flight model request is cancelled")
        feed(dictation(sentenceCount: 20), to: coordinator)
        sleep(milliseconds: 100)
        expectEqual(await_ { await recorder.inputs.count }, 1, "nothing new starts after cancelling")
        expect(await_ { await coordinator.finish(waitingAtMost: 1) } == nil, "a cancelled dictation streams nothing")
    }

    private static func testFinishWaitsOnlyBrieflyForAPartInFlight() {
        // The part is expected to fit the wait (its estimate is under 2 s)
        // but the model is slower: release waits no longer than the bound
        // and uses the part's basic text.
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder, delay: .seconds(5)))
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 12), to: coordinator)
        expect(await_ { await eventually { await recorder.inputs.count == 1 } }, "a part is in flight")
        let started = Date()
        let result = await_ { await coordinator.finish(waitingAtMost: 2) }
        let waited = Date().timeIntervalSince(started)
        expect(waited >= 1.9 && waited < 2.5, "finish waited \(waited)s, not its bound")
        expectEqual(result?.parts.count, 1, "the in-flight part is still used")
        expect(result?.parts.first?.cleanedByModel == false, "with its basic text")
        expect(await_ { await eventually { await recorder.cancellations == 1 } }, "and its model request is cancelled")
    }

    private static func testFinishDoesNotWaitForAPartThatCannotFinishInTime() {
        // Just started, its estimate (well over a second for a few hundred
        // characters) is longer than the wait: waiting would only make the
        // release slower than cleaning that text with the tail.
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder, delay: .seconds(5)))
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 12), to: coordinator)
        expect(await_ { await eventually { await recorder.inputs.count == 1 } }, "a part is in flight")
        let started = Date()
        let result = await_ { await coordinator.finish(waitingAtMost: 0.5) }
        let waited = Date().timeIntervalSince(started)
        expect(waited < 0.2, "finish waited \(waited)s for a part that could not finish")
        expect(result == nil, "the part is dropped so its text joins the tail")
        expect(await_ { await eventually { await recorder.cancellations == 1 } }, "and its model request is cancelled at once")
    }

    private static func testFinishWaitsForAPartThatIsAboutToComplete() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder, delay: .milliseconds(250)))
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 12), to: coordinator)
        expect(await_ { await eventually { await recorder.inputs.count == 1 } }, "a part is in flight")
        let result = await_ { await coordinator.finish(waitingAtMost: 2.5) }
        expectEqual(result?.parts.count, 1, "one part")
        expect(result?.parts.first?.cleanedByModel == true, "the part that finished inside the bound is the model's")
    }

    private static func testIdentityCleanupThroughTheCoordinatorReassemblesTheTranscript() {
        let identity = StreamingSmartCleanup.Operations(
            isAvailable: { true },
            prepareSession: {},
            basicCleanup: { raw, _ in raw.trimmingCharacters(in: .whitespacesAndNewlines) },
            smartCleanup: { input, _, _, _ in .cleaned(text: input, prompt: "", elapsed: 0) }
        )
        for count in [10, 40] {
            let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: identity)
            coordinator.provide(context: context)
            let text = dictation(sentenceCount: count) + " Press enter"
            feed(text, to: coordinator, pieceSize: 31)
            guard let result = await_({ await eventuallyFinish(coordinator, partsAtLeast: 1) }) else { fail("expected parts") }
            guard let tail = StreamedCleanupAssembly.remainingTail(of: text, afterStreamed: result.parts.map(\.raw)) else {
                fail("prefix check failed on an unchanged transcript")
            }
            expectEqual(StreamedCleanupAssembly.join(result.parts.map(\.output) + [tail]), text,
                        "identity cleanup reassembles the transcript exactly (\(count) sentences)")
            expect(tail.hasSuffix("Press enter"), "the trailing command is in the tail")
        }
    }

    private static func testASessionIsPrewarmedBeforeEachPartIsNeeded() {
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder))
        coordinator.provide(context: context)
        // Fed at a (much compressed) speaking pace.
        var rest = Substring(dictation(sentenceCount: 30))
        while !rest.isEmpty {
            let piece = rest.prefix(23)
            rest = rest.dropFirst(piece.count)
            coordinator.receive(String(piece))
            sleep(milliseconds: 3)
        }
        guard let result = await_({ await eventuallyFinish(coordinator, partsAtLeast: 3) }) else { fail("expected parts") }
        let events = await_ { await recorder.events }
        expectEqual(events.first, "prepare", "a session is prewarmed before the first part needs it")
        let prepares = events.filter { $0 == "prepare" }.count
        expect(prepares >= result.parts.count - 1, "and again for the parts after it (\(prepares) for \(result.parts.count) parts)")
        expect(!zip(events, events.dropFirst()).contains { $0 == "prepare" && $1 == "prepare" },
               "never twice without a part using it")
    }

    private static func testPartsKeepTheirOwnBudgetPerDictation() {
        // A model that needs 30 s for a part: the dictation's own budget
        // learns that, and the next part is not even attempted.
        let recorder = Recorder()
        let coordinator = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder) { _, input in
            .cleaned(text: input, prompt: "", elapsed: 30)
        })
        coordinator.provide(context: context)
        feed(dictation(sentenceCount: 30), to: coordinator)
        guard let result = await_({ await eventuallyFinish(coordinator, partsAtLeast: 2) }) else { fail("expected parts") }
        expectEqual(await_ { await recorder.inputs.count }, 1, "after a very slow part the next is not sent to the model")
        expect(result.parts[0].cleanedByModel && !result.parts[1].cleanedByModel, "the next part keeps its basic text")
    }

    private static func testATimeoutWhileSpeakingOnlyStopsThatDictation() {
        let first = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: Recorder()) { _, _ in
            .failed(reason: "timed out", kind: .timedOut)
        })
        first.provide(context: context)
        feed(dictation(sentenceCount: 30), to: first)
        expect(await_ { await eventually { await first.partsSoFar.count == 1 } }, "the first dictation's part times out")
        first.cancel()
        // The next dictation starts with a fresh budget: no cool-down.
        let recorder = Recorder()
        let next = StreamingSmartCleanup(wakePhrases: nil, minimumToStream: 0, operations: operations(recorder: recorder))
        next.provide(context: context)
        feed(dictation(sentenceCount: 30), to: next)
        expect(await_ { await eventually { await next.partsSoFar.count >= 2 } }, "the next dictation still streams")
        expect(await_ { await next.partsSoFar.allSatisfy(\.cleanedByModel) }, "and its parts reach the model")
        next.cancel()
    }

    private static func testTheKillSwitchReadsAnyFalseValue() {
        let suite = "streaming-smart-cleanup-tests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fail("could not make a defaults suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = StreamingSmartCleanup.enabledDefaultsKey
        expect(StreamingSmartCleanup.isEnabled(in: defaults), "on when never set")
        // `defaults write … -bool NO`, `-string false`, a launch argument
        // (`-streaming_smart_cleanup_enabled NO`, read as a string) and 0.
        for off: Any in [false, "false", "NO", "no", 0] {
            defaults.set(off, forKey: key)
            expect(!StreamingSmartCleanup.isEnabled(in: defaults), "off for \(off)")
        }
        for on: Any in [true, "YES", "true", 1] {
            defaults.set(on, forKey: key)
            expect(StreamingSmartCleanup.isEnabled(in: defaults), "on for \(on)")
        }
    }

    // MARK: - Async helpers

    private static func eventuallyFinish(_ coordinator: StreamingSmartCleanup, partsAtLeast count: Int) async -> StreamingSmartCleanup.Result? {
        _ = await eventually { await coordinator.partsSoFar.count >= count }
        return await coordinator.finish(waitingAtMost: 1.5)
    }

    private static func eventually(timeout: TimeInterval = 3, _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T?
    }

    /// Runs async test code from the synchronous runner.
    private static func await_<T>(_ body: @escaping @Sendable () async -> T) -> T {
        let semaphore = DispatchSemaphore(value: 0)
        let box = Box<T>()
        Task.detached {
            box.value = await body()
            semaphore.signal()
        }
        semaphore.wait()
        return box.value!
    }

    private static func sleep(milliseconds: Int) {
        Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
    }

    private static func fail(_ message: String, line: UInt = #line) -> Never {
        print("StreamingSmartCleanupTests failure at line \(line): \(message)")
        exit(1)
    }

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition { fail(message, line: line) }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: UInt = #line) {
        if actual != expected {
            fail("\(message)\n  expected: \(String(reflecting: expected))\n  actual:   \(String(reflecting: actual))", line: line)
        }
    }

    /// A translation shares no words with what was said, so a part cannot
    /// be checked against its source the way plain cleanup is; the whole
    /// dictation is cleaned in one request instead.
    private static func testTranslationsAreNotStreamed() {
        let suite = "megaphone.tests.streaming.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(StreamingSmartCleanup.shouldStream(outputLanguage: "", in: defaults))
        precondition(StreamingSmartCleanup.shouldStream(outputLanguage: "  ", in: defaults))
        precondition(!StreamingSmartCleanup.shouldStream(outputLanguage: "Spanish", in: defaults))
        defaults.set(false, forKey: StreamingSmartCleanup.enabledDefaultsKey)
        precondition(!StreamingSmartCleanup.shouldStream(outputLanguage: "", in: defaults))
    }
}
