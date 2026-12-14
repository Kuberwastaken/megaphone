import Foundation

/// A meeting track's recogniser only knows how much audio it has been fed.
/// These tests pin down how that is mapped back onto meeting time from each
/// buffer's capture time, so missing audio can't shift later lines.
enum MeetingTrackClockTests {
    static func run() {
        testContiguousAudioKeepsOneAnchor()
        testAGapInDeliveredAudioDoesNotShiftLaterLines()
        testJitterIsNotAGap()
        testDriftIsCorrectedWithoutRunningBackwards()
        testDroppedBuffersAreNotCounted()
        testBothTracksShareOneOrigin()
        if !failures.isEmpty {
            fatalError("MeetingTrackClockTests: \(failures.count) failed\n" + failures.joined(separator: "\n"))
        }
    }

    private static func testContiguousAudioKeepsOneAnchor() {
        var clock = MeetingTrackClock()
        expectEqual(clock.meetingTime(1.5), 1.5)  // nothing fed yet: unchanged
        clock.feed(duration: 1, capturedAt: 2.0)
        clock.feed(duration: 1, capturedAt: 3.0)
        clock.feed(duration: 1, capturedAt: 4.02)
        expectEqual(clock.anchors.count, 1)
        expectEqual(clock.fed, 3)
        expectEqual(clock.meetingTime(0), 2)
        expectEqual(clock.meetingTime(2.5), 4.5)
    }

    private static func testAGapInDeliveredAudioDoesNotShiftLaterLines() {
        // The mic engine is rebuilt after a device change: six seconds of
        // audio never arrive, and the recogniser hears the next buffer as if
        // it followed straight on.
        var clock = MeetingTrackClock()
        clock.feed(duration: 1, capturedAt: 2)
        clock.feed(duration: 1, capturedAt: 3)
        clock.feed(duration: 1, capturedAt: 10)
        clock.feed(duration: 1, capturedAt: 11)
        expectEqual(clock.anchors.count, 2)
        expectEqual(clock.meetingTime(1.5), 3.5)   // before the gap: as it was
        expectEqual(clock.meetingTime(2.5), 10.5)  // after it: when it was said
        expectEqual(clock.meetingTime(3.9), 11.9)
    }

    private static func testJitterIsNotAGap() {
        var clock = MeetingTrackClock()
        clock.feed(duration: 0.1, capturedAt: 5)
        clock.feed(duration: 0.1, capturedAt: 5.3)  // 0.2 s late
        clock.feed(duration: 0.1, capturedAt: 5.1)  // 0.1 s early
        expectEqual(clock.anchors.count, 1)
        expectEqual((clock.meetingTime(0.3) * 1000).rounded() / 1000, 5.3)
    }

    private static func testDriftIsCorrectedWithoutRunningBackwards() {
        // The device's sample clock runs fast against the host clock: after
        // a while the fed audio is ahead of when it was captured.
        var clock = MeetingTrackClock()
        clock.feed(duration: 60, capturedAt: 0)
        clock.feed(duration: 60, capturedAt: 59.6)
        expectEqual(clock.anchors.count, 2)
        expectEqual(clock.meetingTime(90), 89.6)
        // Audio can arrive late, never seconds early: a stamp far behind
        // where the track already is is ignored, not followed backwards.
        clock.feed(duration: 1, capturedAt: 10)
        expectEqual(clock.anchors.count, 2)
        expectEqual((clock.meetingTime(120.5) * 1000).rounded() / 1000, 120.1)
    }

    private static func testDroppedBuffersAreNotCounted() {
        // While the model loads, a full backlog drops buffers. They are never
        // fed, so they don't advance the recogniser's timeline; the next one
        // that is fed carries its own capture time.
        var clock = MeetingTrackClock()
        clock.feed(duration: 1, capturedAt: 0)
        clock.feed(duration: 1, capturedAt: 6)
        expectEqual(clock.meetingTime(1.2), 6.2)
    }

    private static func testBothTracksShareOneOrigin() {
        // One host-clock origin for the meeting: the same instant on either
        // track maps to the same meeting time, whatever each track's audio did.
        let origin = MeetingTrackClock.hostOrigin(hostNow: 1_000, secondsSinceMeetingStart: 30)
        expectEqual(origin, 970)
        var mic = MeetingTrackClock(), system = MeetingTrackClock()
        mic.feed(duration: 2, capturedAt: 1_005 - origin)
        system.feed(duration: 1, capturedAt: 1_000 - origin)
        system.feed(duration: 1, capturedAt: 1_004 - origin)  // a stall
        expectEqual(mic.meetingTime(0.5), 35.5)
        expectEqual(system.meetingTime(1.5), 34.5)
    }

    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition { failures.append("  line \(line): \(message)") }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected { failures.append("  line \(line): expected \(expected), got \(actual)") }
    }
}
