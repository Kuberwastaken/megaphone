import Foundation

/// Decides whether Smart cleanup is worth waiting for.
///
/// The on-device model rewrites a dictation at a fairly steady rate, so a long
/// passage takes proportionally longer — and a fixed time limit meant every
/// long dictation waited out the full limit, was abandoned, and fell back to
/// basic cleanup anyway. This estimates the wait up front from the passage
/// length and the model's measured speed: when the model cannot finish inside
/// the ceiling the dictation is pasted straight away with basic cleanup, and
/// when the model has just timed out it is left alone for a while instead of
/// making the next dictations wait too.
struct SmartCleanupBudget {
    /// The wait is never shorter than this, so a cold model gets a fair try.
    static let shortestWait: TimeInterval = 1.5
    /// The longest anyone is kept waiting for cleanup.
    static let longestWait: TimeInterval = 3.5
    /// The longest a part cleaned while the user is still speaking may take.
    /// Nobody is waiting on it, but parts are cleaned one at a time and the
    /// next one is usually ready within twenty seconds of speech.
    static let longestWaitWhileSpeaking: TimeInterval = 8

    /// Model start-up, independent of length.
    private static let overhead: TimeInterval = 0.3
    /// About 350 characters a second on Apple silicon when the model is warm.
    private static let assumedSecondsPerCharacter = 1.0 / 350
    /// Headroom over the estimate before a response counts as timed out.
    private static let headroom = 1.75
    /// Shorter successes are mostly start-up cost and say little about speed.
    private static let fewestCharactersToLearnFrom = 40
    private static let coolDowns: [TimeInterval] = [30, 120, 600]

    enum SkipReason: Equatable {
        /// The model could not return this much text inside the ceiling.
        case tooLongToFinishInTime
        /// It timed out moments ago; stop making dictations wait on it.
        case modelIsNotKeepingUp
    }

    enum Decision: Equatable {
        case run(timeout: TimeInterval)
        case skip(SkipReason)
    }

    private var secondsPerCharacter = SmartCleanupBudget.assumedSecondsPerCharacter
    private var consecutiveTimeouts = 0
    private var coolingDownUntil: Date?

    /// How long the model is expected to take for this many characters, at
    /// the speed learned so far.
    func estimatedSeconds(characters: Int) -> TimeInterval {
        Self.overhead + Double(characters) * secondsPerCharacter
    }

    func decision(characters: Int, now: Date) -> Decision {
        if let coolingDownUntil, now < coolingDownUntil { return .skip(.modelIsNotKeepingUp) }
        let estimate = estimatedSeconds(characters: characters)
        guard estimate <= Self.longestWait else { return .skip(.tooLongToFinishInTime) }
        return .run(timeout: Swift.min(Self.longestWait, Swift.max(Self.shortestWait, estimate * Self.headroom)))
    }

    /// For a part of a dictation cleaned while the user is still speaking.
    /// The cool-down after a timeout applies as usual, but the release
    /// ceiling does not: the model gets three times its estimate, at least
    /// the release ceiling and at most `longestWaitWhileSpeaking`.
    func decisionWhileSpeaking(characters: Int, now: Date) -> Decision {
        if let coolingDownUntil, now < coolingDownUntil { return .skip(.modelIsNotKeepingUp) }
        let estimate = estimatedSeconds(characters: characters)
        guard estimate <= Self.longestWaitWhileSpeaking else { return .skip(.tooLongToFinishInTime) }
        return .run(timeout: Swift.min(Self.longestWaitWhileSpeaking, Swift.max(Self.longestWait, estimate * 3)))
    }

    mutating func recordSuccess(characters: Int, elapsed: TimeInterval) {
        consecutiveTimeouts = 0
        coolingDownUntil = nil
        guard characters >= Self.fewestCharactersToLearnFrom else { return }
        let observed = Swift.max(elapsed - Self.overhead, 0.05) / Double(characters)
        secondsPerCharacter = 0.7 * secondsPerCharacter + 0.3 * observed
    }

    mutating func recordTimeout(now: Date) {
        consecutiveTimeouts += 1
        coolingDownUntil = now.addingTimeInterval(Self.coolDowns[Swift.min(consecutiveTimeouts, Self.coolDowns.count) - 1])
        // A timeout is evidence the model is slower than assumed right now.
        secondsPerCharacter = Swift.min(secondsPerCharacter * 1.5, Self.assumedSecondsPerCharacter * 6)
    }
}
