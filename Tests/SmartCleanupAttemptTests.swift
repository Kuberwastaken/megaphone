import Foundation

enum SmartCleanupAttemptTests {
    static func run() {
        testACancelledCallerLeavesTheNextDictationsSessionAlone()
        testAPartTimingOutWhileSpeakingLeavesReleaseDecisionsAlone()
    }

    /// Parts cleaned while the user speaks are judged by their dictation's
    /// own budget. A timeout there must not put the release budget into a
    /// cool-down (skipping the release tail and the next dictations).
    private static func testAPartTimingOutWhileSpeakingLeavesReleaseDecisionsAlone() {
        let processor = AppleFoundationModelsPostProcessor()
        let (before, attempt, after) = await_ { () -> (SmartCleanupBudget.Decision, SmartCleanupAttempt, SmartCleanupBudget.Decision) in
            let before = await processor.cleanupDecision(characters: 300)
            // A timeout no model can meet: times out when the model is
            // available, fails as unavailable otherwise.
            let attempt = await processor.attemptPartCleanup(
                "We should write the rollback steps down before the upgrade.",
                context: context, settings: settings,
                textBeforeCaret: nil, precedingDictation: nil, timeout: 0.001
            )
            return (before, attempt, await processor.cleanupDecision(characters: 300))
        }
        guard case .failed = attempt else {
            print("SmartCleanupAttemptTests failure: expected the part to fail, got \(attempt)")
            exit(1)
        }
        if before != after {
            print("SmartCleanupAttemptTests failure: a part's timeout changed the release decision: \(before) -> \(after)")
            exit(1)
        }
    }

    private static let settings = DictationCleanupSettings(
        customVocabulary: "", wordCorrections: "", customSystemPrompt: "", customContextPrompt: "",
        outputLanguage: "", punctuationStyle: .standard, formality: .balanced
    )
    private static let context = AppContext(appName: "Notes", bundleIdentifier: nil, windowTitle: nil,
                                            selectedText: nil, textBeforeCaret: nil, currentActivity: "")

    /// A release that was cancelled (the user started the next dictation)
    /// may still reach cleanup afterwards. It must give up before touching
    /// the sessions prepared for the dictation now in progress.
    private static func testACancelledCallerLeavesTheNextDictationsSessionAlone() {
        let processor = AppleFoundationModelsPostProcessor()
        let nextDictation = UUID()
        let (attempt, survived) = await_ { () -> (SmartCleanupAttempt, Bool) in
            await processor.prepare(sessionID: nextDictation)
            let preparedBefore = await processor.hasPreparedSession(nextDictation)
            let stale = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await processor.attemptCleanup(
                    "the old dictation's tail", context: context, settings: settings,
                    textBeforeCaret: nil, sessionID: UUID()
                )
            }
            let attempt = await stale.value
            let preparedAfter = await processor.hasPreparedSession(nextDictation)
            // When the model is unavailable nothing was prepared to lose.
            return (attempt, !preparedBefore || preparedAfter)
        }
        guard case .failed = attempt else {
            print("SmartCleanupAttemptTests failure: a cancelled caller still ran cleanup (\(attempt))")
            exit(1)
        }
        if !survived {
            print("SmartCleanupAttemptTests failure: a cancelled caller discarded the next dictation's prepared session")
            exit(1)
        }
    }

    private final class Box<T>: @unchecked Sendable { var value: T? }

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
}
