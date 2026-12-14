import Foundation

/// When one buffer of meeting audio was captured and when it reached the
/// app, both in meeting time on the host clock. The wall clock is used only
/// once per meeting, to place meeting time zero (`MeetingTrackClock.origin`).
struct MeetingCaptureStamp: Equatable {
    /// The buffer's first sample, from the audio callback's host time; nil
    /// when the callback gave none.
    var captured: TimeInterval?
    /// When the buffer was handed to the app.
    var arrived: TimeInterval
}

extension MeetingCaptureStamp {
    /// From host-clock seconds: the callback's capture time (nil when it was
    /// missing or invalid), the host clock read on arrival, and the meeting's
    /// origin on the host clock.
    init(hostSeconds: TimeInterval?, arrivalHostSeconds: TimeInterval, origin: TimeInterval) {
        self.init(captured: hostSeconds.map { $0 - origin }, arrived: arrivalHostSeconds - origin)
    }

    /// From host ticks as audio callbacks give them: `hostTime` is nil or 0
    /// when the callback had no valid host time.
    init(hostTime: UInt64?, arrivalHostTime: UInt64, origin: TimeInterval) {
        self.init(
            hostSeconds: hostTime.flatMap { $0 > 0 ? Self.seconds(hostTime: $0) : nil },
            arrivalHostSeconds: Self.seconds(hostTime: arrivalHostTime),
            origin: origin
        )
    }

    /// Host ticks (`mach_absolute_time`) in seconds.
    static func seconds(hostTime ticks: UInt64) -> TimeInterval {
        Double(ticks) * timebase
    }

    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()
}

/// Maps a consumer's timeline (seconds of audio it has been given: the
/// recogniser, or the file the diarizer reads) onto meeting time.
///
/// Both consumers see audio as one unbroken stream, but it isn't: the mic
/// engine is rebuilt on a device change, the watchdog restarts a silent tap,
/// a full backlog drops buffers. Counting samples alone shifts everything
/// after a gap earlier by the gap, for good, and out of step with the other
/// track. Each buffer is recorded here as it is handed over, with its stamp:
///
/// - The first buffer picks the mode. With a capture time, the clock follows
///   capture times. Without one, it is exactly the old clock: the first
///   buffer's arrival less its length, then samples fed, and arrival times
///   are never compared again.
/// - In capture mode a buffer whose capture time disagrees with the mapping
///   by more than `tolerance` opens a candidate correction. It is applied
///   only once later buffers agree with it: `lateConfirmation` seconds of
///   audio for a gap, `earlyConfirmation` for audio that looks early (sample
///   clock drift). A single bogus stamp is dropped when the next buffer
///   agrees with the mapping again. Stamps more than `maxEarlyCorrection`
///   early are ignored.
/// - A correction never maps a point earlier than the time already reached
///   there: a gap jumps forward, and an early correction holds meeting time
///   still until capture time catches up. The mapping never runs backwards.
///
/// A confirmed correction applies from the buffer that opened it, so audio
/// fed while it was pending is re-timed too; results that were already
/// timed during that window (a second at most) keep their earlier times.
struct MeetingTrackClock: Equatable {
    enum Mode: Equatable { case captured, arrival }

    struct Anchor: Equatable {
        /// Seconds of audio fed before the anchored buffer.
        var fed: TimeInterval
        /// Meeting time at that point.
        var meeting: TimeInterval
        /// Seconds of audio after `fed` that stay at `meeting` (an early
        /// correction absorbed without running backwards).
        var hold: TimeInterval = 0
    }

    private struct Candidate: Equatable {
        var fed: TimeInterval
        var offset: TimeInterval
        var support: TimeInterval = 0
    }

    private(set) var mode: Mode?
    private(set) var anchors: [Anchor] = []
    /// Seconds of audio fed so far.
    private(set) var fed: TimeInterval = 0
    private var candidate: Candidate?

    /// Callback timing jitters by milliseconds and buffer lengths are
    /// rounded; a disagreement under this isn't a gap.
    var tolerance: TimeInterval = 0.25
    /// Audio that must agree before a gap is believed.
    var lateConfirmation: TimeInterval = 0.2
    /// Audio that must agree before an early correction is believed.
    var earlyConfirmation: TimeInterval = 1
    /// The sample clock drifts by a fraction of a second an hour; a stamp
    /// seconds early is a bad stamp, not drift.
    var maxEarlyCorrection: TimeInterval = 1

    /// The host-clock reading at meeting time zero, computed once per
    /// meeting and shared by both tracks.
    static func origin(hostNow: TimeInterval, secondsSinceMeetingStart: TimeInterval) -> TimeInterval {
        hostNow - secondsSinceMeetingStart
    }

    /// Records one buffer as it is handed to the consumer.
    mutating func feed(duration: TimeInterval, stamp: MeetingCaptureStamp) {
        let duration = max(0, duration)
        defer { fed += duration }
        guard let mode else {
            if let captured = stamp.captured {
                mode = .captured
                anchors = [Anchor(fed: fed, meeting: max(0, captured))]
            } else {
                mode = .arrival
                anchors = [Anchor(fed: fed, meeting: max(0, stamp.arrived - duration))]
            }
            return
        }
        // The old clock, or a buffer the callback didn't stamp: contiguous.
        guard mode == .captured, let captured = stamp.captured else { return }

        let offset = captured - meetingTime(fed)
        if abs(offset) <= tolerance {
            candidate = nil  // in step: whatever was pending was a stray stamp
            return
        }
        if offset < -maxEarlyCorrection { return }
        guard var pending = candidate, abs(offset - pending.offset) <= tolerance else {
            candidate = Candidate(fed: fed, offset: offset)
            return
        }
        pending.support += duration
        candidate = pending
        guard pending.support >= (pending.offset > 0 ? lateConfirmation : earlyConfirmation) else { return }
        let reached = meetingTime(pending.fed)
        anchors.append(pending.offset > 0
            ? Anchor(fed: pending.fed, meeting: reached + pending.offset)
            : Anchor(fed: pending.fed, meeting: reached, hold: -pending.offset))
        candidate = nil
    }

    /// Meeting time of a moment on the consumer's timeline.
    func meetingTime(_ consumerTime: TimeInterval) -> TimeInterval {
        guard let anchor = anchors.last(where: { $0.fed <= consumerTime }) ?? anchors.first else {
            return consumerTime
        }
        return anchor.meeting + max(0, consumerTime - anchor.fed - anchor.hold)
    }
}

extension DiarResult {
    /// The diarizer's segments moved from file time onto meeting time, so
    /// they line up with transcript segments after a gap in the audio.
    func retimed(by clock: MeetingTrackClock) -> DiarResult {
        var result = self
        result.segments = segments.map { segment in
            let start = clock.meetingTime(segment.start)
            return DiarSegment(start: start, end: max(start, clock.meetingTime(segment.end)), speaker: segment.speaker)
        }
        return result
    }
}
