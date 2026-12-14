import Foundation

enum SmartCleanupBudgetTests {
    static func run() {
        testShortDictationRunsWithABoundedWait()
        testWaitGrowsWithLengthUpToTheCeiling()
        testDictationTheModelCannotFinishIsSkipped()
        testATimeoutOpensACoolDown()
        testRepeatedTimeoutsBackOffFurther()
        testSuccessClosesTheCoolDownAndLearnsSpeed()
        testASlowModelNarrowsWhatIsAttempted()
        testTinyDictationsDoNotSkewTheSpeedEstimate()
        testWhileSpeakingAPartGetsMoreTimeThanARelease()
        testWhileSpeakingTheCoolDownIsStillRespected()
        testWhileSpeakingAPartTooLongEvenForThatIsSkipped()
        testTheEstimateFollowsTheLearnedSpeed()
    }

    private static func testTheEstimateFollowsTheLearnedSpeed() {
        var budget = SmartCleanupBudget()
        let fresh = budget.estimatedSeconds(characters: 350)
        expect(fresh > 1 && fresh < 1.6, "about a second for 350 characters at the assumed speed (\(fresh))")
        for _ in 0..<8 { budget.recordSuccess(characters: 350, elapsed: 3.0) }
        expect(budget.estimatedSeconds(characters: 350) > fresh * 1.5, "a slow model raises the estimate")
    }

    private static func testWhileSpeakingAPartGetsMoreTimeThanARelease() {
        // Nobody waits on a part cleaned while the user is still talking, so
        // the release ceiling does not apply; a cold or busy model gets room.
        let budget = SmartCleanupBudget()
        let release = timeout(budget.decision(characters: 270, now: start)) ?? 0
        let speaking = timeout(budget.decisionWhileSpeaking(characters: 270, now: start)) ?? 0
        expect(speaking > release, "a part cleaned while speaking gets longer than a release would")
        expect(speaking >= SmartCleanupBudget.longestWait, "never less than the release ceiling")
        let long = timeout(budget.decisionWhileSpeaking(characters: 1_000, now: start)) ?? .infinity
        expect(long <= SmartCleanupBudget.longestWaitWhileSpeaking, "but still bounded")
        expect(timeout(budget.decisionWhileSpeaking(characters: 1_000, now: start)) != nil,
               "a part the release path would skip is still attempted while speaking")
    }

    private static func testWhileSpeakingTheCoolDownIsStillRespected() {
        var budget = SmartCleanupBudget()
        budget.recordTimeout(now: start)
        expectEqual(budget.decisionWhileSpeaking(characters: 300, now: start.addingTimeInterval(5)), .skip(.modelIsNotKeepingUp))
    }

    private static func testWhileSpeakingAPartTooLongEvenForThatIsSkipped() {
        let budget = SmartCleanupBudget()
        expectEqual(budget.decisionWhileSpeaking(characters: 6_000, now: start), .skip(.tooLongToFinishInTime))
    }

    private static let start = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private static func timeout(_ decision: SmartCleanupBudget.Decision) -> TimeInterval? {
        if case .run(let timeout) = decision { return timeout }
        return nil
    }

    private static func testShortDictationRunsWithABoundedWait() {
        let budget = SmartCleanupBudget()
        let wait = timeout(budget.decision(characters: 80, now: start))
        expect(wait != nil, "a short dictation is cleaned up")
        expect((wait ?? 0) >= SmartCleanupBudget.shortestWait, "the wait is never shorter than the floor")
        expect((wait ?? .infinity) <= SmartCleanupBudget.longestWait, "the wait never exceeds the ceiling")
    }

    private static func testWaitGrowsWithLengthUpToTheCeiling() {
        let budget = SmartCleanupBudget()
        let short = timeout(budget.decision(characters: 100, now: start)) ?? 0
        let medium = timeout(budget.decision(characters: 600, now: start)) ?? 0
        expect(medium > short, "a longer dictation is given longer")
        expect(medium <= SmartCleanupBudget.longestWait, "but never more than the ceiling")
    }

    private static func testDictationTheModelCannotFinishIsSkipped() {
        // Three minutes of speech. No amount of waiting inside the ceiling
        // gets this back from the model; waiting first and falling back
        // anyway is the worst of both.
        let budget = SmartCleanupBudget()
        expectEqual(budget.decision(characters: 2_500, now: start), .skip(.tooLongToFinishInTime))
    }

    private static func testATimeoutOpensACoolDown() {
        var budget = SmartCleanupBudget()
        budget.recordTimeout(now: start)
        expectEqual(budget.decision(characters: 80, now: start.addingTimeInterval(5)), .skip(.modelIsNotKeepingUp))
        expect(timeout(budget.decision(characters: 80, now: start.addingTimeInterval(31))) != nil,
               "the model is tried again once the cool-down ends")
    }

    private static func testRepeatedTimeoutsBackOffFurther() {
        var budget = SmartCleanupBudget()
        budget.recordTimeout(now: start)
        budget.recordTimeout(now: start.addingTimeInterval(40))
        expectEqual(budget.decision(characters: 80, now: start.addingTimeInterval(40 + 60)), .skip(.modelIsNotKeepingUp))
        expect(timeout(budget.decision(characters: 80, now: start.addingTimeInterval(40 + 121))) != nil,
               "the second cool-down is two minutes")
        budget.recordTimeout(now: start.addingTimeInterval(200))
        expectEqual(budget.decision(characters: 80, now: start.addingTimeInterval(200 + 500)), .skip(.modelIsNotKeepingUp))
        expect(timeout(budget.decision(characters: 80, now: start.addingTimeInterval(200 + 601))) != nil,
               "the cool-down tops out at ten minutes")
    }

    private static func testSuccessClosesTheCoolDownAndLearnsSpeed() {
        var budget = SmartCleanupBudget()
        budget.recordTimeout(now: start)
        budget.recordSuccess(characters: 300, elapsed: 0.9)
        expect(timeout(budget.decision(characters: 80, now: start.addingTimeInterval(1))) != nil,
               "a success ends the cool-down")
        // A fast Mac earns longer dictations.
        var fast = SmartCleanupBudget()
        expectEqual(fast.decision(characters: 1_800, now: start), .skip(.tooLongToFinishInTime))
        for _ in 0..<8 { fast.recordSuccess(characters: 1_000, elapsed: 1.1) }
        expect(timeout(fast.decision(characters: 1_800, now: start)) != nil,
               "measured speed, not a fixed length, decides what is attempted")
    }

    private static func testASlowModelNarrowsWhatIsAttempted() {
        var slow = SmartCleanupBudget()
        expect(timeout(slow.decision(characters: 700, now: start)) != nil, "700 characters fit the default estimate")
        for _ in 0..<8 { slow.recordSuccess(characters: 400, elapsed: 3.0) }
        expectEqual(slow.decision(characters: 700, now: start), .skip(.tooLongToFinishInTime))
        // A timeout is itself evidence the model is slower than assumed.
        var timedOut = SmartCleanupBudget()
        timedOut.recordTimeout(now: start)
        timedOut.recordTimeout(now: start.addingTimeInterval(60))
        expectEqual(timedOut.decision(characters: 700, now: start.addingTimeInterval(3_600)), .skip(.tooLongToFinishInTime))
    }

    private static func testTinyDictationsDoNotSkewTheSpeedEstimate() {
        // "Yes." in 0.2 s is all start-up cost and says nothing about speed.
        var budget = SmartCleanupBudget()
        let before = budget.decision(characters: 900, now: start)
        for _ in 0..<20 { budget.recordSuccess(characters: 4, elapsed: 0.2) }
        expectEqual(budget.decision(characters: 900, now: start), before)
    }

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition {
            print("SmartCleanupBudgetTests failure at line \(line): \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected {
            print("SmartCleanupBudgetTests failure at line \(line): expected \(expected), got \(actual)")
            exit(1)
        }
    }
}
