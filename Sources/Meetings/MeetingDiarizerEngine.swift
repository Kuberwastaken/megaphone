import CoreML
import Foundation
import os

private let diarizerEngineLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "DiarizerEngine")

/// On-device acoustic speaker diarization for one audio track, via the two
/// pyannote CoreML models (downloaded by `MeetingDiarizerModel`). Turns 16 kHz
/// mono audio into `[(start, end, speaker)]` without FluidAudio or any Swift
/// package: segmentation → powerset decode → clean-frame WeSpeaker embeddings →
/// cosine-centroid clustering. The algorithm mirrors FluidAudio's pyannote
/// pipeline (Apache-2.0) and Hyprnote's `pyannote-local`; constants are theirs.
///
/// This is the mic track's answer for in-room speakers, where no UI signal
/// exists. It runs after a meeting ends (batch), off the main actor.
final class MeetingDiarizerEngine {
    // pyannote/WeSpeaker geometry (from each model's metadata.json).
    private static let sampleRate = 16_000
    private static let windowSamples = 160_000          // 10 s chunk
    private static let segmentFrames = 589              // segmentation output frames per chunk
    private static let powersetClasses = 7
    private static let localSlots = 3                   // speakers a single chunk can separate
    private static let embeddingDim = 256
    private static let windowSeconds = 10.0
    private static let frameSeconds = windowSeconds / Double(segmentFrames)
    // Powerset class index -> which local speaker slots are active.
    private static let powerset: [[Int]] = [[], [0], [1], [2], [0, 1], [0, 2], [1, 2]]

    // Clustering knobs (FluidAudio SpeakerManager defaults).
    private static let assignThreshold: Float = 0.65    // cosine distance: same speaker if below
    private static let updateThreshold: Float = 0.45    // tighter gate for folding into a centroid
    private static let minSlotSeconds = 1.0             // a chunk slot shorter than this is ignored

    private let segmentation: MLModel
    private let embedding: MLModel

    /// Loads the installed models, or nil when speaker detection isn't downloaded.
    init?() {
        guard let urls = MeetingDiarizerModel.installedModelURLs else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        config.allowLowPrecisionAccumulationOnGPU = true
        guard let seg = try? MLModel(contentsOf: urls.segmentation, configuration: config),
              let emb = try? MLModel(contentsOf: urls.embedding, configuration: config) else {
            os_log(.error, log: diarizerEngineLog, "failed to load diarizer models")
            return nil
        }
        segmentation = seg
        embedding = emb
    }

    /// One speaker turn on the track.
    struct Turn { var start: TimeInterval; var end: TimeInterval; var speaker: Int; var embedding: [Float] }

    /// Diarizes a whole track. `samples` is mono; it is resampled to 16 kHz if
    /// needed. Returns a `DiarResult` whose speaker ids are "S0", "S1", …
    func diarize(samples rawSamples: [Float], sampleRate: Double) -> DiarResult {
        let samples = Self.resampleTo16k(rawSamples, from: sampleRate)
        guard samples.count >= Self.sampleRate else { return .empty }   // under 1s, nothing to do

        var clusters = SpeakerClusters()
        var turns: [Turn] = []

        var offset = 0
        while offset < samples.count {
            let windowStart = Double(offset) / Double(Self.sampleRate)
            let chunk = Self.windowSlice(samples, from: offset, length: Self.windowSamples)
            if let binarized = segment(chunk) {
                for slot in 0..<Self.localSlots {
                    guard let (start, end) = Self.slotSpan(binarized, slot: slot) else { continue }
                    if end - start < Self.minSlotSeconds { continue }
                    let mask = Self.cleanMask(binarized, slot: slot)
                    guard let vector = embed(chunk, mask: mask) else { continue }
                    let speaker = clusters.assign(vector, duration: Float(end - start))
                    turns.append(Turn(start: windowStart + start, end: windowStart + end, speaker: speaker, embedding: vector))
                }
            }
            offset += Self.windowSamples
        }

        return Self.result(from: turns)
    }

    // MARK: Model passes

    /// Runs segmentation and decodes the powerset into a [frame][slot] binary
    /// activity grid.
    private func segment(_ chunk: [Float]) -> [[Bool]]? {
        guard let audio = try? MLMultiArray(shape: [1, 1, NSNumber(value: Self.windowSamples)], dataType: .float32) else { return nil }
        let pointer = audio.dataPointer.assumingMemoryBound(to: Float.self)
        for i in 0..<Self.windowSamples { pointer[i] = i < chunk.count ? chunk[i] : 0 }
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: audio)]),
              let output = try? segmentation.prediction(from: provider),
              let segments = output.featureValue(for: "segments")?.multiArrayValue else { return nil }

        let sp = segments.dataPointer.assumingMemoryBound(to: Float.self)
        let classes = Self.powersetClasses
        var grid = [[Bool]](repeating: [Bool](repeating: false, count: Self.localSlots), count: Self.segmentFrames)
        for f in 0..<Self.segmentFrames {
            var best = 0
            for c in 1..<classes where sp[f * classes + c] > sp[f * classes + best] { best = c }
            for slot in Self.powerset[best] { grid[f][slot] = true }
        }
        return grid
    }

    /// Extracts a 256-d embedding for one local slot from its clean frames.
    private func embed(_ chunk: [Float], mask: [Float]) -> [Float]? {
        guard let waveform = try? MLMultiArray(shape: [3, NSNumber(value: Self.windowSamples)], dataType: .float32),
              let maskArray = try? MLMultiArray(shape: [3, NSNumber(value: Self.segmentFrames)], dataType: .float32) else { return nil }
        let wp = waveform.dataPointer.assumingMemoryBound(to: Float.self)
        // Slot 0 = the chunk, loop-padded to the full window (zero-pad degrades
        // short-tail embeddings); slots 1-2 stay zero.
        let n = max(1, chunk.count)
        for i in 0..<Self.windowSamples { wp[i] = chunk.isEmpty ? 0 : chunk[i % n] }
        let mp = maskArray.dataPointer.assumingMemoryBound(to: Float.self)
        for f in 0..<Self.segmentFrames { mp[f] = f < mask.count ? mask[f] : 0 }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            "waveform": MLFeatureValue(multiArray: waveform),
            "mask": MLFeatureValue(multiArray: maskArray),
        ]), let output = try? embedding.prediction(from: provider),
            let result = output.featureValue(for: "embedding")?.multiArrayValue else { return nil }

        let ep = result.dataPointer.assumingMemoryBound(to: Float.self)
        var vector = [Float](repeating: 0, count: Self.embeddingDim)
        for i in 0..<Self.embeddingDim { vector[i] = ep[i] }        // slot 0
        return vector.contains(where: { !$0.isFinite }) ? nil : vector
    }

    // MARK: Frame geometry

    /// First and last active time (seconds, within the window) for a slot.
    private static func slotSpan(_ grid: [[Bool]], slot: Int) -> (TimeInterval, TimeInterval)? {
        var first = -1, last = -1
        for f in 0..<grid.count where grid[f][slot] {
            if first < 0 { first = f }
            last = f
        }
        guard first >= 0 else { return nil }
        return (Double(first) * frameSeconds, Double(last + 1) * frameSeconds)
    }

    /// A per-frame soft mask for a slot, keeping only frames where this slot is
    /// the single active speaker (overlap frames are zeroed so they can't
    /// pollute the embedding) — FluidAudio's clean-frame rule.
    private static func cleanMask(_ grid: [[Bool]], slot: Int) -> [Float] {
        grid.map { frame in (frame[slot] && frame.filter { $0 }.count < 2) ? Float(1) : Float(0) }
    }

    // MARK: Audio

    private static func windowSlice(_ samples: [Float], from offset: Int, length: Int) -> [Float] {
        let end = min(offset + length, samples.count)
        return offset < end ? Array(samples[offset..<end]) : []
    }

    /// Linear resample to 16 kHz mono. Good enough for diarization; the models
    /// are not sensitive to resampler quality the way word recognition is.
    static func resampleTo16k(_ samples: [Float], from sampleRate: Double) -> [Float] {
        guard sampleRate > 0, Int(sampleRate) != sampleRate16k else { return samples }
        let ratio = Double(sampleRate16k) / sampleRate
        let count = Int(Double(samples.count) * ratio)
        guard count > 1, samples.count > 1 else { return samples }
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let pos = Double(i) / ratio
            let lo = Int(pos), frac = Float(pos - Double(lo))
            out[i] = lo + 1 < samples.count ? samples[lo] * (1 - frac) + samples[lo + 1] * frac : samples[min(lo, samples.count - 1)]
        }
        return out
    }
    private static let sampleRate16k = 16_000

    // MARK: Assembly

    /// Turns per-window speaker turns into a merged, time-sorted result.
    private static func result(from turns: [Turn]) -> DiarResult {
        let sorted = turns.sorted { $0.start < $1.start }
        var segments: [DiarSegment] = []
        var speakingTimes: [String: TimeInterval] = [:]
        for turn in sorted {
            let id = "S\(turn.speaker)"
            speakingTimes[id, default: 0] += turn.end - turn.start
            if var last = segments.last, last.speaker == id, turn.start - last.end <= MeetingDiarizer.mergeGapThreshold {
                last.end = turn.end
                segments[segments.count - 1] = last
            } else {
                segments.append(DiarSegment(start: turn.start, end: turn.end, speaker: id))
            }
        }
        return DiarResult(segments: segments, speakingTimes: speakingTimes, embeddings: nil)
    }
}
