import AVFoundation
import Foundation
import os

private let audioWriterLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "MeetingAudio")

/// Records one meeting track to a temporary 16 kHz mono file, so the acoustic
/// diarizer can run on it after the call. Only used when speaker detection is
/// installed; the file is deleted once diarization finishes, so raw audio is
/// never kept around. Writing is converted to 16 kHz mono on the way in (what
/// the diarizer wants, and the smallest footprint) on a private serial queue.
final class MeetingTrackAudioWriter: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "com.kuberwastaken.megaphone.meeting-audio")
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var converterSource: AVAudioFormat?
    private var failed = false
    /// The file's own clock: it keeps every delivered buffer, including
    /// those the recogniser's backlog drops, so it maps file time to meeting
    /// time separately from the transcription track.
    private var clock = MeetingTrackClock()
    static let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    init(url: URL) { self.url = url }

    func append(_ buffer: AVAudioPCMBuffer, stamp: MeetingCaptureStamp) {
        guard buffer.frameLength > 0 else { return }
        queue.async { [self] in
            guard !failed else { return }
            guard let converted = convert(buffer) else { return }
            if file == nil {
                file = try? AVAudioFile(forWriting: url, settings: Self.targetFormat.settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
                if file == nil { failed = true; return }
            }
            do {
                try file?.write(from: converted)
                clock.feed(duration: Double(buffer.frameLength) / buffer.format.sampleRate, stamp: stamp)
            } catch { os_log(.error, log: audioWriterLog, "audio write failed: %{public}@", error.localizedDescription); failed = true }
        }
    }

    /// Closes the file and returns its URL, with the clock that maps its
    /// time onto meeting time, if any audio was written.
    func finish() -> (url: URL, clock: MeetingTrackClock)? {
        queue.sync {
            let wrote = file != nil
            file = nil
            return wrote && !failed ? (url, clock) : nil
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == Self.targetFormat { return buffer }
        if converter == nil || converterSource != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.targetFormat)
            converterSource = buffer.format
        }
        guard let converter else { return nil }
        let ratio = Self.targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true; status.pointee = .haveData; return buffer
        }
        return (error == nil && out.frameLength > 0) ? out : nil
    }

    /// Reads a 16 kHz mono file written by this writer into samples.
    static func samples(at url: URL) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return nil }
        do { try file.read(into: buffer) } catch { return nil }
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}
