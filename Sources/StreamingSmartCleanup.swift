import Foundation

/// Cleans the finished sentences of a long dictation while the user is still
/// speaking, so only the last bit is left for the model on release.
///
/// Speech arrives at about 15 characters a second and the on-device model
/// rewrites at roughly 300, so each completed chunk is usually cleaned long
/// before the next one is ready. One dictation owns one instance. Finalized
/// text from the recogniser goes in through `receive(_:)`; once the app
/// context has arrived (`provide(context:)`), chunks from
/// `SmartCleanupChunker` are cleaned strictly in order, one at a time, each
/// in a fresh model session: the deterministic pass first, then the model.
/// A part whose model cleanup fails, is rejected, or times out keeps its own
/// deterministic text — never nothing.
///
/// On release, `finish(waitingAtMost:)` returns what was cleaned; the caller
/// checks it against the final transcript and cleans the remaining tail the
/// usual way. `cancel()` abandons everything, including model work in flight.
actor StreamingSmartCleanup {
    struct Operations: Sendable {
        /// Whether the on-device model can be used at all right now.
        var isAvailable: @Sendable () async -> Bool
        /// Prewarms a fresh model session for the next part.
        var prepareSession: @Sendable () async -> Void
        /// The deterministic pass for one part's raw text.
        var basicCleanup: @Sendable (_ raw: String, _ context: AppContext) async -> String
        /// One model request in a fresh session, given up after `timeout`.
        /// `precedingPart` is the cleaned part before this one, nil for the
        /// first part (which continues the text before the caret instead).
        var smartCleanup: @Sendable (
            _ input: String,
            _ context: AppContext,
            _ precedingPart: String?,
            _ timeout: TimeInterval
        ) async -> SmartCleanupAttempt
    }

    struct WakePhrases: Sendable {
        let plainMegaphoneEnabled: Bool
    }

    struct Part: Sendable, Equatable {
        /// The recogniser's text for this part, exactly as received.
        let raw: String
        /// The model's cleanup (not yet enforced), or the deterministic text
        /// when it fell back (which already is).
        let output: String
        let cleanedByModel: Bool
        let prompt: String
    }

    struct Result: Sendable {
        let parts: [Part]
        /// The cleaned part the text cleaned on release continues.
        var partBeforeTail: String? { parts.last?.output }
    }

    enum StopReason: Equatable, Sendable {
        /// The dictation opens with a wake phrase: it is a command.
        case wakePhrase
        case modelUnavailable
        /// A timeout or a budget cool-down: stop adding to the model's load.
        case modelNotKeepingUp
    }

    private enum Phase: Equatable {
        case streaming
        case stopped(StopReason)
        case finishing
        case finished
        case cancelled
    }

    private struct InFlight {
        let id: Int
        let raw: String
        var basic: String?
        /// When its model request started, if it has.
        var modelStartedAt: Date?
        var task: Task<Void, Never>?
    }

    /// Below about this many characters the release budget cleans the
    /// whole dictation in one go, as it always has, so nothing is streamed:
    /// streaming only starts once a dictation has clearly outgrown that.
    static let defaultMinimumToStream = 900

    /// Setting this `UserDefaults` key to false turns streaming off without
    /// a release; there is no UI for it.
    static let enabledDefaultsKey = "streaming_smart_cleanup_enabled"

    /// On unless the key holds a false value, of whatever type it was
    /// written as: `-bool NO`, the string "false" or "NO" (as a launch
    /// argument gives it), or 0.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledDefaultsKey) == nil || defaults.bool(forKey: enabledDefaultsKey)
    }

    /// Whether a dictation is cleaned in parts while it is spoken. Not when
    /// the result is a translation: it shares no words with what was said,
    /// so a part cannot be checked against its source the way plain cleanup
    /// is, and the whole dictation goes to the model in one request.
    static func shouldStream(outputLanguage: String, in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(in: defaults) && outputLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private let operations: Operations
    private let wakePhrases: WakePhrases?
    private let minimumToStream: Int
    private let inbox = Inbox()
    private var chunker = SmartCleanupChunker()
    private var context: AppContext?
    private var completed: [Part] = []
    private var inFlight: InFlight?
    private var nextPartID = 0
    private var sessionRequestedForNextPart = false
    private var phase = Phase.streaming
    /// This dictation's own view of the model's speed and timeouts. Parts
    /// never touch the release budget, so a slow or timed-out part cannot
    /// make the release (or the next dictation) skip Smart cleanup.
    private var partBudget = SmartCleanupBudget()
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameter wakePhrases: nil when wake commands are off, so no
    ///   opening counts as one.
    /// - Parameter minimumToStream: characters received before any part is
    ///   handed out.
    init(
        wakePhrases: WakePhrases?,
        minimumToStream: Int = StreamingSmartCleanup.defaultMinimumToStream,
        operations: Operations
    ) {
        self.wakePhrases = wakePhrases
        self.minimumToStream = minimumToStream
        self.operations = operations
    }

    // MARK: - Input (any thread)

    /// The next finalized piece of transcript. Pieces must be passed in the
    /// order the recogniser produced them; they are processed in that order.
    nonisolated func receive(_ text: String) {
        inbox.append(text)
        Task { await self.drainInbox() }
    }

    /// The app context captured at recording start. Nothing is cleaned until
    /// it arrives, so parts get the same context the release path uses.
    nonisolated func provide(context: AppContext) {
        inbox.setContext(context)
        Task { await self.drainInbox() }
    }

    /// The user let go of the key: no new part starts from here on, even
    /// from text the recogniser finalises while the release commits. A part
    /// already in flight carries on, for `finish(waitingAtMost:)` to use.
    nonisolated func stopStartingParts() {
        inbox.markReleased()
    }

    /// Abandons this dictation's streamed cleanup, cancelling model work.
    nonisolated func cancel() {
        Task { await self.cancelNow() }
    }

    // MARK: - Release

    /// Stops cleaning new parts and returns what was cleaned. A part in
    /// flight is waited for, at most `limit` seconds, only when the
    /// dictation's budget expects it to finish in that time; one still
    /// running after the wait is used with its deterministic text. A part
    /// not expected to finish in time is cancelled at once and left out, so
    /// its words join the tail rather than making release wait for nothing.
    /// Nil when nothing was streamed or streaming was cancelled or ruled out.
    func finish(waitingAtMost limit: TimeInterval) async -> Result? {
        switch phase {
        case .cancelled, .stopped(.wakePhrase), .finishing, .finished:
            return nil
        case .streaming, .stopped:
            phase = .finishing
        }
        if let part = inFlight {
            let characters = (part.basic ?? part.raw).count
            let elapsed = part.modelStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            if partBudget.estimatedSeconds(characters: characters) - elapsed > limit {
                part.task?.cancel()
                inFlight = nil
            }
        }
        if inFlight != nil {
            let timer = Task {
                try? await Task.sleep(for: .seconds(limit))
                self.resumeWaiters()
            }
            await withCheckedContinuation { waiters.append($0) }
            timer.cancel()
        }
        guard phase == .finishing else { return nil }
        phase = .finished
        var parts = completed
        if let inFlight {
            inFlight.task?.cancel()
            if let basic = inFlight.basic {
                parts.append(Part(raw: inFlight.raw, output: basic, cleanedByModel: false, prompt: ""))
            }
            // Without even its deterministic text the part is left out, and
            // its words become part of the tail.
            self.inFlight = nil
        }
        return parts.isEmpty ? nil : Result(parts: parts)
    }

    /// Parts completed so far, for observation.
    var partsSoFar: [Part] { completed }

    // MARK: - Work

    private func drainInbox() {
        let (texts, newContext) = inbox.takeAll()
        for text in texts { chunker.append(text) }
        if context == nil, let newContext { context = newContext }
        startNextPartIfReady()
    }

    private func startNextPartIfReady() {
        guard phase == .streaming, inFlight == nil, !inbox.isReleased, let context else { return }
        if chunker.handedOut.isEmpty, let wakePhrases, WakePhraseMatcher.detect(
            in: chunker.pending,
            plainMegaphoneEnabled: wakePhrases.plainMegaphoneEnabled
        ) != nil {
            phase = .stopped(.wakePhrase)
            return
        }
        let received = chunker.handedOut.count + chunker.pending.count
        guard received >= minimumToStream, let raw = chunker.nextChunk() else {
            // A part is coming soon: have its session warm when it does.
            if received >= minimumToStream, chunker.pending.count >= SmartCleanupChunker.shortestChunk {
                requestSessionForNextPart()
            }
            return
        }
        // This part takes the prewarmed session, if there is one.
        sessionRequestedForNextPart = false
        let id = nextPartID
        nextPartID += 1
        let precedingPart = completed.last?.output
        let operations = operations
        inFlight = InFlight(id: id, raw: raw)
        inFlight?.task = Task {
            guard await operations.isAvailable() else {
                self.abandonPart(id, because: .modelUnavailable)
                return
            }
            let basic = await operations.basicCleanup(raw, context)
            guard self.recordBasic(basic, forPart: id) else { return }
            let attempt: SmartCleanupAttempt
            switch self.partBudget.decisionWhileSpeaking(characters: basic.count, now: Date()) {
            case .skip(let reason):
                attempt = .skipped(reason)
            case .run(let timeout):
                if self.inFlight?.id == id { self.inFlight?.modelStartedAt = Date() }
                attempt = await operations.smartCleanup(basic, context, precedingPart, timeout)
                self.record(attempt, characters: basic.count)
            }
            self.completePart(id, with: attempt)
        }
    }

    private func recordBasic(_ basic: String, forPart id: Int) -> Bool {
        guard inFlight?.id == id, phase == .streaming || phase == .finishing else { return false }
        inFlight?.basic = basic
        return true
    }

    private func completePart(_ id: Int, with attempt: SmartCleanupAttempt) {
        guard let part = inFlight, part.id == id, let basic = part.basic,
              phase == .streaming || phase == .finishing else { return }
        inFlight = nil
        switch attempt {
        case .cleaned(let text, let prompt, _):
            completed.append(Part(raw: part.raw, output: text, cleanedByModel: true, prompt: prompt))
        case .skipped(let reason):
            completed.append(Part(raw: part.raw, output: basic, cleanedByModel: false, prompt: ""))
            if reason == .modelIsNotKeepingUp { stop(.modelNotKeepingUp) }
        case .failed(_, let kind):
            completed.append(Part(raw: part.raw, output: basic, cleanedByModel: false, prompt: ""))
            if kind.modelIsStruggling { stop(.modelNotKeepingUp) }
        }
        resumeWaiters()
        requestSessionForNextPart()
        startNextPartIfReady()
    }

    private func record(_ attempt: SmartCleanupAttempt, characters: Int) {
        switch attempt {
        case .cleaned(_, _, let elapsed):
            partBudget.recordSuccess(characters: characters, elapsed: elapsed)
        case .failed(_, .timedOut):
            partBudget.recordTimeout(now: Date())
        case .failed, .skipped:
            break
        }
    }

    private func requestSessionForNextPart() {
        guard phase == .streaming, !sessionRequestedForNextPart, !inbox.isReleased else { return }
        sessionRequestedForNextPart = true
        let operations = operations
        Task { await operations.prepareSession() }
    }

    /// Drops the part in flight entirely — its text goes to the tail.
    private func abandonPart(_ id: Int, because reason: StopReason) {
        guard inFlight?.id == id else { return }
        inFlight = nil
        stop(reason)
        resumeWaiters()
    }

    private func stop(_ reason: StopReason) {
        if phase == .streaming { phase = .stopped(reason) }
    }

    private func cancelNow() {
        phase = .cancelled
        inFlight?.task?.cancel()
        inFlight = nil
        resumeWaiters()
    }

    private func resumeWaiters() {
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }
}

/// Hands text and context from any thread to the actor in arrival order:
/// whichever drain runs first takes everything queued so far.
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private var context: AppContext?
    private var released = false

    var isReleased: Bool {
        lock.lock()
        defer { lock.unlock() }
        return released
    }

    func markReleased() {
        lock.lock()
        released = true
        lock.unlock()
    }

    func append(_ text: String) {
        lock.lock()
        texts.append(text)
        lock.unlock()
    }

    func setContext(_ context: AppContext) {
        lock.lock()
        self.context = context
        lock.unlock()
    }

    func takeAll() -> ([String], AppContext?) {
        lock.lock()
        defer { lock.unlock() }
        let taken = (texts, context)
        texts.removeAll()
        context = nil
        return taken
    }
}
