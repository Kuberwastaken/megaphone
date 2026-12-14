import Foundation

/// Everything one dictation's cleanup depends on, read once, so a whole
/// dictation and each part of one cleaned while the user is still speaking
/// go through exactly the same steps with exactly the same preferences.
struct DictationCleanupSettings: Sendable {
    let vocabulary: [String]
    let corrections: [TranscriptTidier.CorrectionMapping]
    let punctuationStyle: TranscriptTidier.PunctuationStyle
    let formality: WritingFormality
    let outputLanguage: String
    let customInstructions: String

    init(
        customVocabulary: String,
        wordCorrections: String,
        customSystemPrompt: String,
        customContextPrompt: String,
        outputLanguage: String,
        punctuationStyle: TranscriptTidier.PunctuationStyle,
        formality: WritingFormality
    ) {
        vocabulary = customVocabulary
            .split { $0 == "," || $0.isNewline }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        corrections = TranscriptTidier.CorrectionMapping.parse(wordCorrections)
        self.punctuationStyle = punctuationStyle
        self.formality = formality
        self.outputLanguage = outputLanguage
        customInstructions = [customSystemPrompt, customContextPrompt]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
    }

    /// Pause punctuation is stripped from the raw transcript first, so every
    /// mode, and the Smart model's input, starts without it.
    func restrainingPausePunctuation(_ transcript: String) -> String {
        TranscriptTidier.restrainPunctuation(transcript, style: punctuationStyle, protectedTerms: vocabulary)
    }

    /// Fillers and stutters go, then the user's own "heard -> written" rules
    /// — once: applying them twice doubles any rule whose replacement
    /// contains what was heard.
    func tidied(_ restrained: String) -> String {
        TranscriptTidier.smartCleanupInput(restrained, corrections: corrections)
    }

    /// The Smart cleanup request for `input`, which continues either the
    /// text before the caret at recording time (`textBeforeCaret`) or, for a
    /// later part of a long dictation, the cleaned part pasted just before
    /// it (`precedingDictation`).
    func request(
        for input: String,
        context: AppContext,
        textBeforeCaret: String?,
        precedingDictation: String? = nil
    ) -> SmartCleanupRequest {
        SmartCleanupRequest(
            transcript: input,
            appName: context.appName,
            bundleIdentifier: context.bundleIdentifier,
            windowTitle: context.windowTitle,
            selectedText: context.selectedText,
            textBeforeCaret: textBeforeCaret,
            precedingDictation: precedingDictation,
            contextSummary: context.contextSummary,
            vocabulary: vocabulary,
            corrections: corrections.map {
                SmartCleanupRequest.Correction(heard: $0.spoken, written: $0.replacement)
            },
            outputLanguage: outputLanguage,
            customInstructions: customInstructions,
            formality: formality,
            punctuationStyle: punctuationStyle
        )
    }

    /// The model treats corrections and punctuation preferences as hints;
    /// both are enforced deterministically on what it returns.
    func enforcingPreferences(on modelOutput: String) -> String {
        TranscriptTidier.restrainPunctuation(
            TranscriptTidier.apply(corrections: corrections, to: modelOutput),
            style: punctuationStyle,
            adjustCase: false,
            protectedTerms: vocabulary
        )
    }
}

/// How one request to the on-device model went.
enum SmartCleanupAttempt: Sendable {
    enum Failure: Sendable, Equatable {
        /// The output was rejected by validation; the model itself is fine.
        case rejected
        case timedOut
        case unavailable
        case cancelled

        /// Whether retrying soon is pointless.
        var modelIsStruggling: Bool { self != .rejected }
    }

    /// The model's text, not yet run through `enforcingPreferences(on:)`.
    case cleaned(text: String, prompt: String, elapsed: TimeInterval)
    /// The budget decided the model could not finish in time.
    case skipped(SmartCleanupBudget.SkipReason)
    /// The model failed, timed out, or its output was rejected.
    case failed(reason: String, kind: Failure)
}

extension AppleFoundationModelsPostProcessor {
    /// Smart cleanup of `input` within the release budget: decides up front
    /// whether the model can finish in time, because waiting on it only to
    /// fall back anyway is the worst outcome. A nil `sessionID` uses a fresh
    /// session.
    func attemptCleanup(
        _ input: String,
        context: AppContext,
        settings: DictationCleanupSettings,
        textBeforeCaret: String?,
        precedingDictation: String? = nil,
        sessionID: UUID?
    ) async -> SmartCleanupAttempt {
        // A cancelled caller — a release abandoned because the next
        // dictation started — must not reach cleanup, which hands out and
        // clears the sessions prepared for the dictation now in progress.
        guard !Task.isCancelled else { return .failed(reason: "cancelled", kind: .cancelled) }
        switch cleanupDecision(characters: input.count) {
        case .skip(let reason):
            return .skipped(reason)
        case .run(let timeout):
            return await attempt(
                settings.request(for: input, context: context, textBeforeCaret: textBeforeCaret, precedingDictation: precedingDictation),
                sessionID: sessionID,
                timeout: timeout,
                partWhileSpeaking: false
            )
        }
    }

    /// One part of a dictation cleaned while the user is still speaking, in
    /// the prewarmed next-part session. The caller's own budget chose
    /// `timeout`, and the outcome is never recorded in the release budget:
    /// a slow or timed-out part must not change what release attempts.
    func attemptPartCleanup(
        _ input: String,
        context: AppContext,
        settings: DictationCleanupSettings,
        textBeforeCaret: String?,
        precedingDictation: String?,
        timeout: TimeInterval
    ) async -> SmartCleanupAttempt {
        guard !Task.isCancelled else { return .failed(reason: "cancelled", kind: .cancelled) }
        return await attempt(
            settings.request(for: input, context: context, textBeforeCaret: textBeforeCaret, precedingDictation: precedingDictation),
            sessionID: nil,
            timeout: timeout,
            partWhileSpeaking: true
        )
    }

    private func attempt(
        _ request: SmartCleanupRequest,
        sessionID: UUID?,
        timeout: TimeInterval,
        partWhileSpeaking: Bool
    ) async -> SmartCleanupAttempt {
        do {
            let response = try await cleanup(request, sessionID: sessionID, timeout: timeout, partWhileSpeaking: partWhileSpeaking)
            return .cleaned(text: response.text, prompt: response.prompt, elapsed: response.elapsed)
        } catch {
            let kind: SmartCleanupAttempt.Failure
            switch error {
            case SmartCleanupError.timedOut: kind = .timedOut
            case SmartCleanupError.unavailable: kind = .unavailable
            case is CancellationError: kind = .cancelled
            default: kind = .rejected
            }
            return .failed(reason: error.localizedDescription, kind: kind)
        }
    }
}
