import Foundation

// Pure assembly of the readable meeting transcript from the two recognised
// tracks. No audio, model, or UI dependencies, so all of it is unit-tested.

enum MeetingTurnBuilder {
    // MARK: Word timing

    /// One attributed run of a recogniser result: some text and, when the
    /// recogniser timed it, the meeting time it covers.
    struct TimedRun: Equatable {
        var text: String
        var start: TimeInterval?
        var end: TimeInterval?
    }

    /// Splits a result's runs into words and gives each word the time of the
    /// runs it was built from. A word spread over several runs spans all of
    /// them; several words in one run share its time evenly; a word with no
    /// timed run fills the gap between its neighbours. nil when nothing was
    /// timed, so a result without timing stores no empty arrays.
    static func wordTimings(runs: [TimedRun], segmentStart: TimeInterval) -> MeetingWordTimings? {
        var words: [String] = []
        var starts: [TimeInterval?] = []
        var ends: [TimeInterval?] = []
        var building = false

        for run in runs {
            // The words this run starts or continues, in order.
            var pieces: [(text: String, continues: Bool)] = []
            var current = ""
            var continues = building
            for character in run.text {
                if character.isWhitespace {
                    if !current.isEmpty { pieces.append((current, continues)) }
                    current = ""
                    continues = false
                } else {
                    current.append(character)
                }
            }
            if !current.isEmpty { pieces.append((current, continues)) }
            building = run.text.last.map { !$0.isWhitespace } ?? building

            let timed = run.start.flatMap { start in run.end.map { (start, max(start, $0)) } }
            for (index, piece) in pieces.enumerated() {
                var span: (TimeInterval, TimeInterval)?
                if let (start, end) = timed {
                    let share = (end - start) / Double(pieces.count)
                    span = (start + share * Double(index), start + share * Double(index + 1))
                }
                if piece.continues, !words.isEmpty {
                    words[words.count - 1] += piece.text
                    if let span {
                        starts[starts.count - 1] = starts[starts.count - 1] ?? span.0
                        ends[ends.count - 1] = span.1
                    }
                } else {
                    words.append(piece.text)
                    starts.append(span?.0)
                    ends.append(span?.1)
                }
            }
        }

        guard !words.isEmpty, starts.contains(where: { $0 != nil }) else { return nil }
        let filled = fillGaps(starts: starts, ends: ends)
        return MeetingWordTimings(
            words: words,
            starts: filled.starts.map { offset($0, from: segmentStart) },
            ends: filled.ends.map { offset($0, from: segmentStart) }
        )
    }

    /// Gives untimed words the gap between the nearest timed neighbours,
    /// shared evenly; leading and trailing untimed words take the edge time.
    private static func fillGaps(starts: [TimeInterval?], ends: [TimeInterval?]) -> (starts: [TimeInterval], ends: [TimeInterval]) {
        var outStarts = [TimeInterval](repeating: 0, count: starts.count)
        var outEnds = outStarts
        var index = 0
        while index < starts.count {
            if let start = starts[index] {
                outStarts[index] = start
                outEnds[index] = ends[index] ?? start
                index += 1
                continue
            }
            // A run of untimed words [index, next).
            var next = index
            while next < starts.count, starts[next] == nil { next += 1 }
            let from = index > 0 ? outEnds[index - 1] : (starts[next] ?? 0)
            let to = next < starts.count ? (starts[next] ?? from) : from
            let share = max(0, to - from) / Double(next - index)
            for k in index..<next {
                outStarts[k] = from + share * Double(k - index)
                outEnds[k] = from + share * Double(k - index + 1)
            }
            index = next
        }
        return (outStarts, outEnds)
    }

    private static func offset(_ time: TimeInterval, from origin: TimeInterval) -> TimeInterval {
        (max(0, time - origin) * 100).rounded() / 100
    }
}
