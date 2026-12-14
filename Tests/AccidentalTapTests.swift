import AVFoundation
import Foundation

enum AccidentalTapTests {
    static func run() {
        testShortSilentTapIsDiscarded()
        testRealRecordingsAreKept()
        testRecordedDurationIsReadFromTheFile()
    }

    /// A brief tap of the hotkey that heard nothing should leave no trace.
    private static func testShortSilentTapIsDiscarded() {
        expect(AccidentalTap.shouldDiscard(rawTranscript: "", pressesEnter: false, recordedDuration: 0.2))
        expect(AccidentalTap.shouldDiscard(rawTranscript: "  \n", pressesEnter: false, recordedDuration: 0.59))
    }

    private static func testRealRecordingsAreKept() {
        // A longer recording that produced nothing is a real "nothing heard".
        expect(!AccidentalTap.shouldDiscard(rawTranscript: "", pressesEnter: false, recordedDuration: 0.6))
        expect(!AccidentalTap.shouldDiscard(rawTranscript: "", pressesEnter: false, recordedDuration: 3))
        // Anything heard, however short, is a dictation.
        expect(!AccidentalTap.shouldDiscard(rawTranscript: "Yes.", pressesEnter: false, recordedDuration: 0.4))
        // A spoken "press enter" leaves an empty transcript but did something.
        expect(!AccidentalTap.shouldDiscard(rawTranscript: "", pressesEnter: true, recordedDuration: 0.5))
        // Unknown length: keep the old behaviour and log it.
        expect(!AccidentalTap.shouldDiscard(rawTranscript: "", pressesEnter: false, recordedDuration: nil))
    }

    private static func testRecordedDurationIsReadFromTheFile() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccidentalTapTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let short = directory.appendingPathComponent("short.wav")
        writeSilence(seconds: 0.25, to: short)
        let long = directory.appendingPathComponent("long.wav")
        writeSilence(seconds: 1.5, to: long)

        expectClose(AccidentalTap.recordedDuration(of: short), 0.25)
        expectClose(AccidentalTap.recordedDuration(of: long), 1.5)
        expect(AccidentalTap.recordedDuration(of: directory.appendingPathComponent("missing.wav")) == nil)
    }

    private static func writeSilence(seconds: Double, to url: URL) {
        let sampleRate = 16_000.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let file = try? AVAudioFile(forWriting: url, settings: format.settings),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(seconds * sampleRate)
              ) else {
            fatalError("Could not create test audio at \(url.path)")
        }
        buffer.frameLength = buffer.frameCapacity
        do {
            try file.write(from: buffer)
        } catch {
            fatalError("Could not write test audio: \(error)")
        }
    }

    private static func expectClose(
        _ actual: TimeInterval?,
        _ expected: TimeInterval,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard let actual, abs(actual - expected) < 0.01 else {
            fatalError("\(file):\(line): expected about \(expected)s, got \(String(describing: actual))")
        }
    }

    private static func expect(_ condition: Bool, file: StaticString = #file, line: UInt = #line) {
        if !condition { fatalError("\(file):\(line): expectation failed") }
    }
}
