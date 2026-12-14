import Foundation

/// Maps one track's recogniser timeline onto meeting time.
///
/// The recogniser times everything by how much audio it has been fed, as if
/// the audio were one unbroken stream. It isn't: the mic engine is rebuilt
/// on a device change, the watchdog restarts a silent tap, a full backlog
/// drops buffers. Counting samples alone shifted every later line earlier
/// by each gap, for good, and out of step with the other track.
///
/// Each fed buffer is recorded with the meeting time its first sample was
/// captured (from the audio callback's host time, on one origin shared by
/// both tracks). Where capture time and fed time disagree by more than
/// `tolerance`, a new anchor is placed, and recogniser times from there on
/// are measured from it. The recogniser itself still hears contiguous
/// audio, exactly as before; only the timestamps change.
struct MeetingTrackClock: Equatable {
    struct Anchor: Equatable {
        /// Seconds of audio fed to the recogniser before this buffer.
        var fed: TimeInterval
        /// Meeting time the buffer's first sample was captured.
        var meeting: TimeInterval
    }

    private(set) var anchors: [Anchor] = []
    /// Seconds of audio fed so far.
    private(set) var fed: TimeInterval = 0
    /// Callback timing jitters by milliseconds, and buffer lengths are
    /// rounded; a disagreement under this isn't a gap.
    var tolerance: TimeInterval = 0.25
    /// The sample clock drifts against the host clock by a fraction of a
    /// second an hour, so a buffer can look slightly early; one that looks
    /// seconds early is a bad stamp, not a real correction, and is ignored.
    var maxEarlyCorrection: TimeInterval = 1

    /// Records one buffer as it is handed to the recogniser.
    mutating func feed(duration: TimeInterval, capturedAt: TimeInterval) {
        if let last = anchors.last {
            let expected = last.meeting + (fed - last.fed)
            let drift = capturedAt - expected
            if abs(drift) > tolerance, drift >= -maxEarlyCorrection {
                anchors.append(Anchor(fed: fed, meeting: capturedAt))
            }
        } else {
            anchors.append(Anchor(fed: fed, meeting: max(0, capturedAt)))
        }
        fed += max(0, duration)
    }

    /// Meeting time of a moment on the recogniser's timeline.
    func meetingTime(_ recogniserTime: TimeInterval) -> TimeInterval {
        guard let anchor = anchors.last(where: { $0.fed <= recogniserTime }) ?? anchors.first else {
            return recogniserTime
        }
        return anchor.meeting + (recogniserTime - anchor.fed)
    }

    /// The host-clock reading at meeting time zero, computed once per
    /// meeting and shared by both tracks.
    static func hostOrigin(hostNow: TimeInterval, secondsSinceMeetingStart: TimeInterval) -> TimeInterval {
        hostNow - secondsSinceMeetingStart
    }
}
