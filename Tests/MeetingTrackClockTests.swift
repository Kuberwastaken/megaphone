import Foundation

/// A meeting track's recogniser, and the diarizer reading the recorded file,
/// only know how much audio they were given. These tests pin down how that
/// is mapped back onto meeting time from each buffer's capture time, so
/// missing audio can't shift later lines or put speaker labels on the wrong
/// lines.
enum MeetingTrackClockTests {
    static func run() {
        testTheOriginIsMeetingTimeZeroOnTheHostClock()
        testAppendStampsComeFromTheHostClock()
        testContiguousAudioKeepsOneAnchor()
        testWithoutHostTimeOnlyTheFirstBufferCounts()
        testAnUnstampedBufferInACapturedTrackIsContiguous()
        testALateBurstIsAGap()
        testOneBogusStampChangesNothing()
        testDroppedBuffersAreAGap()
        testAnEarlyCorrectionMustPersist()
        testALargeEarlyOffsetNeedsALongerConfirmation()
        testACaptureTimeInTheFutureIsIgnored()
        testDriftStaysWithinTheCorrectionStep()
        testMappingNeverRunsBackwardsOnFuzzedStreams()
        testMappingNeverRunsBackwardsAcrossAnAnchor()
        testDiarizationSharesTheClock()
        testADiarizerSegmentIsCutAtAGap()
        testAResultAcrossAGapIsSplit()
        testABacklogDropSplitsTheResultButNotTheFile()
        if !failures.isEmpty {
            fatalError("MeetingTrackClockTests: \(failures.count) failed\n" + failures.joined(separator: "\n"))
        }
    }

    // MARK: - Stamps

    private static func testTheOriginIsMeetingTimeZeroOnTheHostClock() {
        // The host clock reads 1000 s, 30 s into the meeting: meeting time
        // zero was host 970 s, for both tracks.
        expectEqual(MeetingTrackClock.origin(hostNow: 1_000, secondsSinceMeetingStart: 30), 970)
    }

    private static func testAppendStampsComeFromTheHostClock() {
        let stamped = MeetingCaptureStamp(hostSeconds: 1_005, arrivalHostSeconds: 1_005.2, origin: 970)
        expectEqual(stamped.captured, 35)
        expectEqual(rounded(stamped.arrived), 35.2)
        // No valid host time from the callback: only the arrival, still on
        // the host clock (never the wall clock).
        let unstamped = MeetingCaptureStamp(hostSeconds: nil, arrivalHostSeconds: 1_005.2, origin: 970)
        expect(unstamped.captured == nil, "no host time means no capture time")
        expectEqual(rounded(unstamped.arrived), 35.2)

        // What capture hands over: host ticks from the callback (0 when the
        // flag said invalid) and the ticks read on arrival.
        let now = mach_absolute_time()
        let uptime = ProcessInfo.processInfo.systemUptime
        expect(abs(MeetingCaptureStamp.seconds(hostTime: now) - uptime) < 0.05, "host ticks convert to host seconds")
        let origin = MeetingCaptureStamp.seconds(hostTime: now) - 10
        let fromTicks = MeetingCaptureStamp(hostTime: now, arrivalHostTime: now, origin: origin)
        expectEqual(fromTicks.captured.map(rounded), 10)
        expectEqual(rounded(fromTicks.arrived), 10)
        for invalid in [nil, 0] as [UInt64?] {
            expect(MeetingCaptureStamp(hostTime: invalid, arrivalHostTime: now, origin: origin).captured == nil,
                   "an invalid host time is no capture time")
        }
    }

    // MARK: - Mapping

    /// Feeds `count` buffers of `step` seconds, the first captured at
    /// `captured` (nil: no host time) and arriving `delay` later.
    private static func feed(_ clock: inout MeetingTrackClock, count: Int, step: TimeInterval = 0.1,
                             captured: TimeInterval?, arrived: TimeInterval? = nil) {
        for k in 0..<count {
            let offset = step * Double(k)
            let capture = captured.map { $0 + offset }
            let arrival = (arrived ?? (captured ?? 0) + step) + offset
            clock.feed(duration: step, stamp: MeetingCaptureStamp(captured: capture, arrived: arrival))
        }
    }

    private static func rounded(_ value: TimeInterval) -> TimeInterval { (value * 1000).rounded() / 1000 }

    private static func testContiguousAudioKeepsOneAnchor() {
        var clock = MeetingTrackClock()
        expectEqual(clock.meetingTime(1.5), 1.5)  // nothing fed yet: unchanged
        feed(&clock, count: 30, captured: 2)
        expectEqual(clock.anchors.count, 1)
        expectEqual(rounded(clock.fed), 3)
        expectEqual(clock.meetingTime(0), 2)
        expectEqual(rounded(clock.meetingTime(2.5)), 4.5)
    }

    private static func testWithoutHostTimeOnlyTheFirstBufferCounts() {
        // Exactly the old clock: first buffer's arrival less its length, then
        // samples fed. A delivery stall later doesn't move anything.
        var clock = MeetingTrackClock()
        feed(&clock, count: 10, captured: nil, arrived: 2.1)
        feed(&clock, count: 10, captured: nil, arrived: 9)  // arrived late after a stall
        feed(&clock, count: 10, captured: 40)               // host time appears later: still ignored
        expectEqual(clock.mode, .arrival)
        expectEqual(clock.anchors.count, 1)
        expectEqual(rounded(clock.meetingTime(0)), 2.0)
        expectEqual(rounded(clock.meetingTime(2.5)), 4.5)
    }

    private static func testAnUnstampedBufferInACapturedTrackIsContiguous() {
        var clock = MeetingTrackClock()
        feed(&clock, count: 10, captured: 0)
        feed(&clock, count: 5, captured: nil, arrived: 30)  // no host time: counted, not compared
        feed(&clock, count: 10, captured: 1.5)
        expectEqual(clock.mode, .captured)
        expectEqual(clock.anchors.count, 1)
        expectEqual(rounded(clock.meetingTime(2.0)), 2.0)
    }

    private static func testALateBurstIsAGap() {
        // The mic engine is rebuilt after a device change: four seconds of
        // audio never arrive, and the recogniser hears the next buffers as
        // if they followed straight on.
        var clock = MeetingTrackClock()
        feed(&clock, count: 30, captured: 0)   // 0–3 s
        feed(&clock, count: 30, captured: 7)   // 7–10 s
        expectEqual(clock.anchors.count, 2)
        expectEqual(rounded(clock.meetingTime(2.95)), 2.95)  // before the gap: as it was
        expectEqual(rounded(clock.meetingTime(3.05)), 7.05)  // after it: when it was said
        expectEqual(rounded(clock.meetingTime(5.5)), 9.5)
    }

    private static func testOneBogusStampChangesNothing() {
        var clock = MeetingTrackClock()
        feed(&clock, count: 30, captured: 0)
        feed(&clock, count: 1, captured: 60)   // one stamp a minute out
        feed(&clock, count: 30, captured: 3.1)
        feed(&clock, count: 1, captured: 5.6)  // one stamp half a second early
        feed(&clock, count: 30, captured: 6.2)
        expectEqual(clock.anchors.count, 1)
        expectEqual(rounded(clock.meetingTime(5.0)), 5.0)
        expectEqual(rounded(clock.meetingTime(9.0)), 9.0)
    }

    private static func testDroppedBuffersAreAGap() {
        // A full backlog drops buffers while the model loads. They are never
        // fed, so the next buffers carry their own capture time.
        var clock = MeetingTrackClock()
        feed(&clock, count: 10, captured: 0)
        feed(&clock, count: 10, captured: 6)
        expectEqual(rounded(clock.meetingTime(1.2)), 6.2)
    }

    private static func testAnEarlyCorrectionMustPersist() {
        // The sample clock runs fast against the host clock: the fed audio
        // gets ahead of when it was captured.
        var brief = MeetingTrackClock()
        feed(&brief, count: 600, captured: 0)
        feed(&brief, count: 5, captured: 59.6)   // early by 0.4 s for half a second
        feed(&brief, count: 10, captured: 60.5)  // back in step
        expectEqual(brief.anchors.count, 1)

        var persistent = MeetingTrackClock()
        feed(&persistent, count: 600, captured: 0)
        feed(&persistent, count: 30, captured: 59.6)  // early by 0.4 s for three seconds
        expectEqual(persistent.anchors.count, 2)
        // The correction holds the time still rather than stepping back...
        expectEqual(rounded(persistent.meetingTime(60.2)), 60.0)
        // ...and then follows the capture time.
        expectEqual(rounded(persistent.meetingTime(62.0)), 61.6)
    }

    private static func testALargeEarlyOffsetNeedsALongerConfirmation() {
        // Five seconds early is far beyond drift: not believed for a few
        // seconds of audio...
        var brief = MeetingTrackClock()
        feed(&brief, count: 100, captured: 0)
        feed(&brief, count: 40, captured: 5)
        feed(&brief, count: 10, captured: 14)
        expectEqual(brief.anchors.count, 1)
        expectEqual(rounded(brief.meetingTime(14.5)), 14.5)
        // ...but adopted once it has held for about five seconds, through a
        // hold rather than a step back.
        var persistent = MeetingTrackClock()
        feed(&persistent, count: 100, captured: 0)
        feed(&persistent, count: 70, captured: 5)
        expectEqual(persistent.anchors.count, 2)
        expectEqual(rounded(persistent.meetingTime(12)), 10)
        expectEqual(rounded(persistent.meetingTime(16.5)), 11.5)
    }

    private static func testACaptureTimeInTheFutureIsIgnored() {
        // The very first stamp is 1.2 s late: a capture time after the buffer
        // arrived is impossible, so that buffer is placed by its arrival.
        var first = MeetingTrackClock()
        feed(&first, count: 30, captured: 1.2, arrived: 0.1)
        feed(&first, count: 30, captured: 3, arrived: 3.1)
        expectEqual(first.mode, .captured)
        expectEqual(first.anchors.count, 1)
        expectEqual(rounded(first.meetingTime(0)), 0)
        expectEqual(rounded(first.meetingTime(4.5)), 4.5)

        // A burst of bogus late stamps (three buffers 5 s late, then twenty
        // 2 s late) that then recovers leaves nothing behind.
        var burst = MeetingTrackClock()
        feed(&burst, count: 30, captured: 0)
        feed(&burst, count: 3, captured: 8, arrived: 3.1)
        feed(&burst, count: 20, captured: 5.3, arrived: 3.4)
        feed(&burst, count: 30, captured: 5.3)
        expectEqual(burst.anchors.count, 1)
        expectEqual(rounded(burst.meetingTime(5.5)), 5.5)
        expectEqual(rounded(burst.meetingTime(8.0)), 8.0)
    }

    private static func testDriftStaysWithinTheCorrectionStep() {
        // A sample clock 200 ppm fast for two hours: every 0.1 s of host time
        // carries 0.10002 s of samples, so fed audio runs 1.44 s ahead.
        var clock = MeetingTrackClock()
        var checks: [(fed: TimeInterval, captured: TimeInterval)] = []
        for k in 0..<72_000 {
            let captured = Double(k) * 0.1
            checks.append((clock.fed, captured))
            clock.feed(duration: 0.1 * 1.0002, stamp: MeetingCaptureStamp(captured: captured, arrived: captured + 0.12))
        }
        let worst = checks.map { abs(clock.meetingTime($0.fed) - $0.captured) }.max() ?? 0
        expect(worst <= 0.3, "drift stays within one correction step, worst \(worst)")
        expect(clock.anchors.count <= 10, "a handful of corrections, got \(clock.anchors.count)")
    }

    /// A small deterministic generator, so fuzzed streams are reproducible.
    private struct Seeded {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
    }

    private static func testMappingNeverRunsBackwardsOnFuzzedStreams() {
        var random = Seeded(state: 42)
        for _ in 0..<500 {
            var clock = MeetingTrackClock()
            var now = random.next() * 5
            for _ in 0..<200 {
                let step = 0.01 + random.next() * 0.09
                if random.next() < 0.02 { now += random.next() * 30 }            // a gap
                var captured: TimeInterval? = now + (random.next() - 0.5) * 0.04  // jitter
                if random.next() < 0.03 { captured = now + (random.next() - 0.5) * 120 }  // bogus
                if random.next() < 0.05 { captured = nil }                       // unstamped
                let arrived = now + random.next() * 0.05
                clock.feed(duration: step, stamp: MeetingCaptureStamp(captured: captured, arrived: arrived))
                now += step * (1 + (random.next() - 0.5) * 0.001)
            }
            let times = stride(from: 0.0, through: clock.fed, by: 0.05).map(clock.meetingTime)
            guard zip(times, times.dropFirst()).allSatisfy({ $0 <= $1 + 1e-9 }) else {
                expect(false, "meeting time decreased on a fuzzed stream")
                return
            }
        }
    }

    private static func testMappingNeverRunsBackwardsAcrossAnAnchor() {
        var clock = MeetingTrackClock()
        feed(&clock, count: 30, captured: 0)
        feed(&clock, count: 30, captured: 7)      // a gap
        feed(&clock, count: 30, captured: 9.4)    // then fast by 0.6 s, persisting
        feed(&clock, count: 30, captured: 12.4)
        expect(clock.anchors.count >= 3, "a gap and an early correction, got \(clock.anchors.count)")
        let times = stride(from: 0.0, through: clock.fed, by: 0.01).map(clock.meetingTime)
        expect(zip(times, times.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 }, "meeting time never decreases")
        for anchor in clock.anchors.dropFirst() {
            expect(clock.meetingTime(anchor.fed) >= clock.meetingTime(anchor.fed - 0.001),
                   "an anchor never maps earlier than the time already reached")
        }
    }

    // MARK: - Diarization

    private static func testDiarizationSharesTheClock() {
        // The recorded file for the diarizer is contiguous: four seconds of
        // audio went missing at file time 6 s (meeting time 6 → 10 s).
        var fileClock = MeetingTrackClock()
        feed(&fileClock, count: 60, captured: 0)    // file 0–6 s  = meeting 0–6 s
        feed(&fileClock, count: 60, captured: 10)   // file 6–12 s = meeting 10–16 s

        // Two voices alternating every three seconds, in file time.
        let diarized = DiarResult(
            segments: [
                DiarSegment(start: 0, end: 3, speaker: "A"), DiarSegment(start: 3, end: 6, speaker: "B"),
                DiarSegment(start: 6, end: 9, speaker: "A"), DiarSegment(start: 9, end: 12, speaker: "B"),
            ],
            speakingTimes: ["A": 6, "B": 6]
        )
        // The transcript, already on meeting time.
        let lines = [(0.5, 2.5), (3.5, 5.5), (10.5, 12.5), (13.5, 15.5)].map {
            MeetingSegment(speaker: .them, start: $0.0, end: $0.1, text: "Line at \($0.0).")
        }
        let retimed = diarized.retimed(by: fileClock)
        expectEqual(retimed.segments.map { rounded($0.start) }, [0, 3, 10, 13])
        expectEqual(retimed.segments.map { rounded($0.end) }, [3, 6, 13, 16])
        expectEqual(retimed.speakingTimes, diarized.speakingTimes)

        let labels = MeetingDiarizer.label(lines, system: retimed, mic: .empty).map(\.speakerLabel)
        expect(labels[0] != nil && labels[0] != labels[1], "two voices: \(labels)")
        expectEqual(labels[2], labels[0])
        expectEqual(labels[3], labels[1])
        // Without the shared clock the lines after the gap get the wrong voice.
        let unshared = MeetingDiarizer.label(lines, system: diarized, mic: .empty).map(\.speakerLabel)
        expect(unshared[2] != unshared[0], "the old mismatch this guards against")
    }

    private static func testADiarizerSegmentIsCutAtAGap() {
        var clock = MeetingTrackClock()
        feed(&clock, count: 30, captured: 0)    // file 0–3 s = meeting 0–3 s
        feed(&clock, count: 30, captured: 33)   // file 3–6 s = meeting 33–36 s
        let one = DiarResult(segments: [DiarSegment(start: 0, end: 6, speaker: "A")], speakingTimes: ["A": 6])
        let retimed = one.retimed(by: clock).segments
        expectEqual(retimed.map { rounded($0.start) }, [0, 33])
        expectEqual(retimed.map { rounded($0.end) }, [3, 36])
        expectEqual(retimed.map(\.speaker), ["A", "A"])
    }

    private typealias Run = MeetingTurnBuilder.TimedRun

    private static func testAResultAcrossAGapIsSplit() {
        // Thirty seconds of audio went missing at recogniser time 3 s. One
        // result spans the cut: one word before it, the rest after.
        var clock = MeetingTrackClock()
        feed(&clock, count: 30, captured: 0)
        feed(&clock, count: 30, captured: 33)
        let runs = [
            Run(text: "So,", start: 2.0, end: 2.4), Run(text: " the", start: 3.1, end: 3.3),
            Run(text: " release", start: 3.3, end: 3.8), Run(text: " moved", start: 3.8, end: 4.2),
            Run(text: " today.", start: 4.2, end: 4.6),
        ]
        let pieces = clock.pieces(ofResult: "So, the release moved today.", start: 2.0, end: 4.6, runs: runs)
        expectEqual(pieces.map(\.text), ["So,", "the release moved today."])
        expectEqual(pieces.map { rounded($0.start) }, [2, 33])
        expectEqual(pieces.map { rounded($0.end) }, [3, 34.6])
        expectEqual(pieces.last?.wordTimings?.starts.map(rounded), [0.1, 0.3, 0.8, 1.2])
        expect(pieces.allSatisfy { piece in
            (piece.wordTimings?.ends.max() ?? 0) <= piece.end - piece.start + 0.001
        }, "no word spans the cut")

        // Labels follow: the voice before the gap gets the first piece, the
        // voice after it the rest, and no line is stretched across the gap.
        let diarized = DiarResult(segments: [DiarSegment(start: 0, end: 3, speaker: "A"), DiarSegment(start: 3, end: 6, speaker: "B")],
                                  speakingTimes: ["A": 3, "B": 3])
        let lines = pieces.map { MeetingSegment(speaker: .them, start: $0.start, end: $0.end, text: $0.text) }
        let labels = MeetingDiarizer.label(lines, system: diarized.retimed(by: clock), mic: .empty).map(\.speakerLabel)
        expect(labels[0] != labels[1], "each side of the gap keeps its own voice: \(labels)")

        // A result that doesn't cross an anchor is one piece, as before.
        let whole = clock.pieces(ofResult: "the release moved today.", start: 3.1, end: 4.6, runs: Array(runs.dropFirst()))
        expectEqual(whole.map(\.text), ["the release moved today."])
        expectEqual(whole.map { rounded($0.start) }, [33.1])
    }

    private static func testABacklogDropSplitsTheResultButNotTheFile() {
        // While the model loads, the track's backlog drops four seconds; the
        // recorded file keeps every buffer. The two clocks differ.
        var file = MeetingTrackClock()
        feed(&file, count: 100, captured: 0)     // file 0–10 s, contiguous
        var track = MeetingTrackClock()
        feed(&track, count: 20, captured: 0)     // recogniser 0–2 s
        feed(&track, count: 40, captured: 6)     // recogniser 2–6 s = meeting 6–10 s

        let pieces = track.pieces(ofResult: "Okay next", start: 1.5, end: 2.5,
                                  runs: [Run(text: "Okay", start: 1.5, end: 1.9), Run(text: " next", start: 2.1, end: 2.5)])
        expectEqual(pieces.map(\.text), ["Okay", "next"])
        expectEqual(pieces.map { rounded($0.start) }, [1.5, 6])

        let diarized = DiarResult(segments: [DiarSegment(start: 0, end: 4, speaker: "A"), DiarSegment(start: 4, end: 10, speaker: "B")],
                                  speakingTimes: ["A": 4, "B": 6])
        expectEqual(diarized.retimed(by: file), diarized)  // the file had no gap
        let lines = pieces.map { MeetingSegment(speaker: .them, start: $0.start, end: $0.end, text: $0.text) }
        let labels = MeetingDiarizer.label(lines, system: diarized.retimed(by: file), mic: .empty).map(\.speakerLabel)
        expect(labels[0] != labels[1], "the file's own clock labels both sides right: \(labels)")
        // Re-timing the file by the track's clock would put "next" on the
        // wrong voice.
        let wrong = MeetingDiarizer.label(lines, system: diarized.retimed(by: track), mic: .empty).map(\.speakerLabel)
        expectEqual(wrong[0], wrong[1])
    }

    // MARK: - Helpers

    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition { failures.append("  line \(line): \(message)") }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected { failures.append("  line \(line): expected \(expected), got \(actual)") }
    }
}
