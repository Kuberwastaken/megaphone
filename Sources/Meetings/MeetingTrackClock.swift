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
///   clock drift), and `largeEarlyConfirmation` for audio more than
///   `maxEarlyCorrection` early. A single bogus stamp is dropped when the
///   next buffer agrees with the mapping again.
/// - A capture time later than the buffer's arrival is impossible and is
///   ignored, the first buffer's included (it is then placed by arrival), so
///   a bogus late stamp can never push the rest of the track forward.
/// - A correction never maps a point earlier than the time already reached
///   there: a gap jumps forward, and an early correction holds meeting time
///   still until capture time catches up. The mapping never runs backwards.
///
/// A correction is a discontinuity: `pieces(ofResult:...)` and
/// `DiarResult.retimed(by:)` cut at it, so no segment or word is stretched
/// across a gap.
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
    /// Audio that must agree before an offset beyond `maxEarlyCorrection` is
    /// believed (a stamp source that was wrong from the start).
    var largeEarlyConfirmation: TimeInterval = 5
    /// A capture time this much after arrival is already impossible.
    var futureTolerance: TimeInterval = 0.05

    /// The host-clock reading at meeting time zero, computed once per
    /// meeting and shared by both tracks.
    static func origin(hostNow: TimeInterval, secondsSinceMeetingStart: TimeInterval) -> TimeInterval {
        hostNow - secondsSinceMeetingStart
    }

    /// Records one buffer as it is handed to the consumer.
    mutating func feed(duration: TimeInterval, stamp: MeetingCaptureStamp) {
        let duration = max(0, duration)
        defer { fed += duration }
        // Captured after it arrived: impossible, so not a capture time.
        let captured = stamp.captured.flatMap { $0 <= stamp.arrived + futureTolerance ? $0 : nil }
        guard let mode else {
            if stamp.captured != nil {
                mode = .captured
                anchors = [Anchor(fed: fed, meeting: max(0, captured ?? stamp.arrived - duration))]
            } else {
                mode = .arrival
                anchors = [Anchor(fed: fed, meeting: max(0, stamp.arrived - duration))]
            }
            return
        }
        // The old clock, or a buffer the callback didn't stamp: contiguous.
        guard mode == .captured, let captured else { return }

        let offset = captured - meetingTime(fed)
        if abs(offset) <= tolerance {
            candidate = nil  // in step: whatever was pending was a stray stamp
            return
        }
        guard var pending = candidate, abs(offset - pending.offset) <= tolerance else {
            candidate = Candidate(fed: fed, offset: offset)
            return
        }
        pending.support += duration
        candidate = pending
        let needed = pending.offset > 0 ? lateConfirmation
            : pending.offset >= -maxEarlyCorrection ? earlyConfirmation : largeEarlyConfirmation
        guard pending.support >= needed else { return }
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

    /// Meeting time approaching a moment from before it: at a gap, the end
    /// of the audio before the gap rather than the start of the audio after.
    func meetingTimeBefore(_ consumerTime: TimeInterval) -> TimeInterval {
        guard let anchor = anchors.last(where: { $0.fed < consumerTime - 0.001 }) ?? anchors.first else {
            return consumerTime
        }
        return anchor.meeting + max(0, consumerTime - anchor.fed - anchor.hold)
    }

    /// Points strictly inside `from...to` (consumer time) where meeting time
    /// jumps: a gap. A stretch of audio crossing one is not continuous.
    /// Cuts within a millisecond of either end are rounding, not a crossing.
    func discontinuities(from start: TimeInterval, to end: TimeInterval) -> [TimeInterval] {
        anchors.dropFirst().map(\.fed).filter { cut in
            cut > start + 0.001 && cut < end - 0.001 && meetingTime(cut) - meetingTimeBefore(cut) > 0.001
        }
    }

    /// Consumer-time stretches of `from...to`, cut at each gap, with their
    /// meeting-time spans.
    func spans(from start: TimeInterval, to end: TimeInterval) -> [(from: TimeInterval, to: TimeInterval, meeting: ClosedRange<TimeInterval>)] {
        let bounds = [start] + discontinuities(from: start, to: end) + [max(start, end)]
        return zip(bounds, bounds.dropFirst()).map { lower, upper in
            let first = meetingTime(lower)
            return (lower, upper, first...max(first, meetingTimeBefore(upper)))
        }
    }

    /// One recogniser result as transcript pieces on meeting time. A result
    /// that crosses a gap becomes one piece per side, its words split by
    /// their own times, so no segment or word spans the gap. Without word
    /// times the whole text goes to the longest side.
    func pieces(ofResult text: String, start: TimeInterval, end: TimeInterval,
                runs: [MeetingTurnBuilder.TimedRun]) -> [MeetingRecognisedPiece] {
        let sides = spans(from: start, to: end)
        let timing = MeetingTurnBuilder.wordTimings(runs: runs, segmentStart: 0)
        guard sides.count > 1, let timing, timing.isUsable else {
            // One side (or no word times to split by): the whole result.
            guard let side = sides.max(by: { ($0.to - $0.from) < ($1.to - $1.from) }) else { return [] }
            return [piece(text: text, words: Array((timing?.words ?? []).indices), timing: timing, side: side)]
        }
        return sides.compactMap { side in
            let words = timing.words.indices.filter { index in
                let at = timing.starts[index]
                return at >= side.from && (at < side.to || side.to == sides.last?.to)
            }
            guard !words.isEmpty else { return nil }
            return piece(text: words.map { timing.words[$0] }.joined(separator: " "), words: words, timing: timing, side: side)
        }
    }

    private func piece(text: String, words: [Int], timing: MeetingWordTimings?,
                       side: (from: TimeInterval, to: TimeInterval, meeting: ClosedRange<TimeInterval>)) -> MeetingRecognisedPiece {
        var piece = MeetingRecognisedPiece(start: side.meeting.lowerBound, end: side.meeting.upperBound, text: text)
        guard let timing, timing.isUsable, !words.isEmpty else { return piece }
        let length = side.meeting.upperBound - side.meeting.lowerBound
        func offset(_ time: TimeInterval) -> TimeInterval {
            let clamped = min(max(time, side.from), side.to)
            let meeting = clamped >= side.to ? meetingTimeBefore(clamped) : meetingTime(clamped)
            return (min(length, max(0, meeting - piece.start)) * 100).rounded() / 100
        }
        piece.wordTimings = MeetingWordTimings(
            words: words.map { timing.words[$0] },
            starts: words.map { offset(timing.starts[$0]) },
            ends: words.map { offset(timing.ends[$0]) }
        )
        return piece
    }
}

/// A piece of one recogniser result, on meeting time.
struct MeetingRecognisedPiece: Equatable {
    var start: TimeInterval
    var end: TimeInterval
    var text: String
    var wordTimings: MeetingWordTimings?
}

extension DiarResult {
    /// The diarizer's segments moved from file time onto meeting time, so
    /// they line up with transcript segments after a gap in the audio. A
    /// segment that crosses a gap is cut there rather than stretched over it.
    func retimed(by clock: MeetingTrackClock) -> DiarResult {
        var result = self
        result.segments = segments.flatMap { segment in
            clock.spans(from: segment.start, to: segment.end).map { span in
                DiarSegment(start: span.meeting.lowerBound, end: span.meeting.upperBound, speaker: segment.speaker)
            }
        }
        return result
    }
}
