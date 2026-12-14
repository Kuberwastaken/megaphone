import AVFoundation
import CoreMedia
import Foundation
import Speech
import os

private let meetingTrackLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "MeetingTrack")

/// One long-running on-device transcription for one audio source of a
/// meeting (the microphone, or the call's system audio).
///
/// Unlike dictation's `SpeechAnalyzerStreamingSession`, which returns a single
/// string at the end, a meeting track runs for as long as the call and emits
/// each finalized phrase as a timestamped `MeetingSegment`, plus volatile
/// partial text for live captions. Buffers can arrive in any PCM format; they
/// are converted to the analyzer's preferred format here.
final class MeetingTranscriptionTrack: @unchecked Sendable {
    let speaker: MeetingSpeaker

    /// Called with each finalized phrase, on an arbitrary queue.
    var onSegment: ((MeetingSegment) -> Void)?
    /// Called with the current in-progress text (empty once finalized).
    var onVolatileText: ((String) -> Void)?

    private let localePreference: String
    private let vocabulary: String
    private let meetingStart: Date

    /// Serializes the mutable state below.
    private let queue = DispatchQueue(label: "com.kuberwastaken.megaphone.meeting-track")
    private var pending: [AVAudioPCMBuffer] = []
    private var finished = false
    private var analyzer: SpeechAnalyzer?
    private var inputBuilder: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?
    private var resultsTask: Task<Void, Error>?
    private var setupTask: Task<Void, Error>?
    /// Meeting time at which this track's first audio arrived; analyzer
    /// timestamps are relative to that.
    private var startOffset: TimeInterval?

    init(speaker: MeetingSpeaker, localePreference: String, vocabulary: String, meetingStart: Date) {
        self.speaker = speaker
        self.localePreference = localePreference
        self.vocabulary = vocabulary
        self.meetingStart = meetingStart
    }

    // MARK: Lifecycle

    func start() {
        setupTask = Task { [self] in
            guard SpeechTranscriber.isAvailable else {
                throw SpeechAnalyzerServiceError.transcriberUnavailable
            }
            let locale = try await SpeechLocaleResolver.resolve(preference: localePreference)
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: [.audioTimeRange]
            )
            try await SpeechAnalyzerService.ensureAssets(for: transcriber, locale: locale)

            let analyzer = SpeechAnalyzer(modules: [transcriber])
            if let context = SpeechAnalyzerService.vocabularyContext(from: vocabulary) {
                try? await analyzer.setContext(context)
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw SpeechAnalyzerServiceError.noCompatibleAudioFormat
            }

            let (inputSequence, builder) = AsyncStream<AnalyzerInput>.makeStream()
            let speaker = self.speaker
            let results = Task<Void, Error> { [weak self] in
                for try await result in transcriber.results {
                    guard let self else { return }
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if result.isFinal {
                        self.onVolatileText?("")
                        guard !text.isEmpty else { continue }
                        let offset = self.queue.sync { self.startOffset } ?? 0
                        let start = result.range.start.seconds.isFinite ? result.range.start.seconds : 0
                        let duration = result.range.duration.seconds.isFinite ? result.range.duration.seconds : 0
                        var segment = MeetingSegment(
                            speaker: speaker,
                            start: offset + start,
                            end: offset + start + duration,
                            text: text
                        )
                        // Keep when each word was said, so the transcript can
                        // be split and interleaved by word rather than by
                        // whole result.
                        segment.wordTimings = MeetingTurnBuilder.wordTimings(
                            runs: Self.timedRuns(result.text).map { run in
                                MeetingTurnBuilder.TimedRun(
                                    text: run.text,
                                    start: run.start.map { offset + $0 },
                                    end: run.end.map { offset + $0 }
                                )
                            },
                            segmentStart: segment.start
                        )
                        self.onSegment?(segment)
                    } else {
                        self.onVolatileText?(text)
                    }
                }
            }
            try await analyzer.start(inputSequence: inputSequence)

            queue.sync {
                self.resultsTask = results
                if self.finished {
                    builder.finish()
                    results.cancel()
                    Task { await analyzer.cancelAndFinishNow() }
                    return
                }
                self.analyzer = analyzer
                self.inputBuilder = builder
                self.analyzerFormat = format
                let backlog = self.pending
                self.pending.removeAll()
                backlog.forEach(self.convertAndYieldLocked)
            }
            os_log(.info, log: meetingTrackLog, "%{public}@ track started (%{public}@)",
                   speaker.label, locale.identifier(.bcp47))
        }
    }

    /// Hands one buffer to the track. The buffer must not be reused by the
    /// caller afterwards (copy tap/IOProc memory before calling).
    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let arrival = Date().timeIntervalSince(meetingStart)
        queue.async { [self] in
            guard !finished else { return }
            if startOffset == nil {
                startOffset = max(0, arrival - Double(buffer.frameLength) / buffer.format.sampleRate)
            }
            if inputBuilder != nil {
                convertAndYieldLocked(buffer)
            } else if pending.count < 2_000 {
                // ~1 minute of backlog while the model loads; beyond that the
                // oldest audio is dropped rather than growing without bound.
                pending.append(buffer)
            }
        }
    }

    /// Flushes the remaining audio through the analyzer and waits for the
    /// last segments.
    func finish() async {
        guard let setupTask else { return }
        do {
            try await setupTask.value
        } catch {
            os_log(.error, log: meetingTrackLog, "%{public}@ track never started: %{public}@",
                   speaker.label, error.localizedDescription)
            return
        }
        var analyzer: SpeechAnalyzer?
        var results: Task<Void, Error>?
        queue.sync {
            finished = true
            inputBuilder?.finish()
            inputBuilder = nil
            analyzer = self.analyzer
            results = self.resultsTask
        }
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
            _ = try await results?.value
        } catch {
            os_log(.error, log: meetingTrackLog, "%{public}@ track finish failed: %{public}@",
                   speaker.label, error.localizedDescription)
        }
        queue.sync {
            self.analyzer = nil
            self.resultsTask = nil
        }
    }

    func cancel() {
        setupTask?.cancel()
        queue.async { [self] in
            finished = true
            pending.removeAll()
            inputBuilder?.finish()
            inputBuilder = nil
            resultsTask?.cancel()
            if let analyzer {
                Task { await analyzer.cancelAndFinishNow() }
            }
            analyzer = nil
        }
    }

    /// The result's attributed runs with their recogniser time, in the
    /// analyzer's own timeline (seconds of audio fed so far).
    private static func timedRuns(_ text: AttributedString) -> [MeetingTurnBuilder.TimedRun] {
        text.runs.map { run in
            let range = run.audioTimeRange
            let start = range.map(\.start.seconds).flatMap { $0.isFinite ? $0 : nil }
            let end = range.map { $0.start.seconds + $0.duration.seconds }.flatMap { $0.isFinite ? $0 : nil }
            return MeetingTurnBuilder.TimedRun(text: String(text[run.range].characters), start: start, end: end)
        }
    }

    // MARK: Conversion

    /// Must run on `queue`.
    private func convertAndYieldLocked(_ buffer: AVAudioPCMBuffer) {
        guard let inputBuilder, let analyzerFormat else { return }
        if buffer.format == analyzerFormat {
            inputBuilder.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || converterSourceFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: analyzerFormat)
            converter?.primeMethod = .none
            converterSourceFormat = buffer.format
        }
        guard let converter else { return }
        let ratio = analyzerFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            os_log(.error, log: meetingTrackLog, "conversion failed: %{public}@", error?.localizedDescription ?? "unknown")
            return
        }
        if converted.frameLength > 0 {
            inputBuilder.yield(AnalyzerInput(buffer: converted))
        }
    }
}

extension AVAudioPCMBuffer {
    /// A deep copy, for buffers whose memory belongs to a Core Audio callback.
    func meetingCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        copy.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            guard let fromData = from.mData, let toData = to.mData else { continue }
            memcpy(toData, fromData, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }
}
