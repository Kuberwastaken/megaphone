import AVFoundation
import Foundation

/// A tap of the dictation hotkey too short to hold speech. Such taps used to
/// be logged as "nothing heard" and keep their audio, crowding real
/// dictations out of the capped history.
enum AccidentalTap {
    /// Recordings shorter than this that heard nothing are accidental.
    static let maximumDuration: TimeInterval = 0.6

    /// Whether a finished recording should leave no trace: nothing was
    /// heard, nothing was asked for, and it was too short to be speech.
    /// A recording of unknown length is kept, so nothing real is lost.
    static func shouldDiscard(
        rawTranscript: String,
        pressesEnter: Bool,
        recordedDuration: TimeInterval?
    ) -> Bool {
        guard let recordedDuration, !pressesEnter,
              rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return recordedDuration < maximumDuration
    }

    /// Length in seconds of a finished audio file, or nil when it cannot be read.
    static func recordedDuration(of fileURL: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: fileURL) else { return nil }
        let sampleRate = file.fileFormat.sampleRate
        guard sampleRate > 0 else { return nil }
        return Double(file.length) / sampleRate
    }
}
