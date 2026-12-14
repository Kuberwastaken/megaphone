import Foundation

// Splits a meeting transcript into the windows that are summarised one at a
// time. Pure: no model, audio or UI, so all of it is unit-tested.

enum MeetingWindowPlanner {
    /// About three minutes of conversation per window: long enough to hold a
    /// thread of discussion, short enough that the small on-device model reads
    /// all of it closely.
    static let targetSeconds: TimeInterval = 180
    /// Same-speaker lines closer together than this are one turn.
    static let turnGap: TimeInterval = 2

    struct Window: Equatable {
        var segments: [MeetingSegment]
        var start: TimeInterval { segments.first?.start ?? 0 }
        var end: TimeInterval { segments.map(\.end).max() ?? start }
    }

    /// The next window from time-ordered pending segments: lines are added
    /// until about `targetSeconds` have passed and a speaker turn ends, or
    /// until the next line would overflow `budgetTokens`. A window only ever
    /// ends between lines, and at a turn boundary unless one turn alone fills
    /// the budget. Returns nil while there isn't a full window yet, unless
    /// `force` is set (the meeting ended, or a saved transcript is replayed).
    static func nextWindow(
        pending: [MeetingSegment],
        budgetTokens: Int,
        targetSeconds: TimeInterval = targetSeconds,
        force: Bool,
        label: (MeetingSegment) -> String,
        estimate: (String) -> Int = MeetingTokenEstimate.conservative
    ) -> Window? {
        let segments = fitted(pending, maxTokens: max(40, budgetTokens / 2), label: label, estimate: estimate)
        guard let first = segments.first else { return nil }
        var tokens = 0
        var lastBoundary: Int?
        for (index, segment) in segments.enumerated() {
            let cost = estimate(line(segment, label: label)) + 1
            if tokens + cost > budgetTokens, index > 0 {
                return Window(segments: Array(segments[..<(lastBoundary ?? index)]))
            }
            tokens += cost
            guard index + 1 < segments.count else { break }
            if isTurnBoundary(segment, segments[index + 1], label: label) {
                lastBoundary = index + 1
                if segment.end - first.start >= targetSeconds {
                    return Window(segments: Array(segments[...index]))
                }
            }
        }
        return force ? Window(segments: segments) : nil
    }

    /// Every window of a finished stretch of transcript, covering all of it.
    static func windows(
        _ segments: [MeetingSegment],
        budgetTokens: Int,
        targetSeconds: TimeInterval = targetSeconds,
        label: (MeetingSegment) -> String,
        estimate: (String) -> Int = MeetingTokenEstimate.conservative
    ) -> [Window] {
        var rest = fitted(segments.sorted { $0.start < $1.start }, maxTokens: max(40, budgetTokens / 2), label: label, estimate: estimate)
        var result: [Window] = []
        while let next = nextWindow(pending: rest, budgetTokens: budgetTokens, targetSeconds: targetSeconds,
                                    force: true, label: label, estimate: estimate), !next.segments.isEmpty {
            result.append(next)
            rest.removeFirst(next.segments.count)
        }
        return result
    }

    /// Splits a window in two at the turn boundary nearest its middle (or
    /// between the middle lines of a single long turn). nil for one line.
    static func halves(_ window: Window, label: (MeetingSegment) -> String) -> (Window, Window)? {
        let segments = window.segments
        guard segments.count >= 2 else { return nil }
        let middle = segments.count / 2
        let boundaries = (1..<segments.count).filter { isTurnBoundary(segments[$0 - 1], segments[$0], label: label) }
        let cut = boundaries.min { abs($0 - middle) < abs($1 - middle) } ?? middle
        return (Window(segments: Array(segments[..<cut])), Window(segments: Array(segments[cut...])))
    }

    static func isTurnBoundary(_ lhs: MeetingSegment, _ rhs: MeetingSegment, label: (MeetingSegment) -> String) -> Bool {
        label(lhs) != label(rhs) || rhs.start - lhs.end >= turnGap
    }

    /// Splits any line too long to share a window into sentence-sized pieces
    /// (word-sized as a last resort) with interpolated times, so even an
    /// unbroken monologue is covered in full without cutting mid-sentence.
    static func fitted(
        _ segments: [MeetingSegment],
        maxTokens: Int,
        label: (MeetingSegment) -> String,
        estimate: (String) -> Int = MeetingTokenEstimate.conservative
    ) -> [MeetingSegment] {
        segments.flatMap { segment -> [MeetingSegment] in
            let overhead = estimate(line(segment, label: label)) - estimate(segment.text)
            let room = max(10, maxTokens - overhead)
            guard estimate(segment.text) > room else { return [segment] }
            var pieces: [String] = []
            var current = ""
            for unit in pieceUnits(segment.text, room: room, estimate: estimate) {
                let candidate = current.isEmpty ? unit : current + " " + unit
                if !current.isEmpty, estimate(candidate) > room {
                    pieces.append(current)
                    current = unit
                } else {
                    current = candidate
                }
            }
            if !current.isEmpty { pieces.append(current) }
            let total = Double(max(1, pieces.reduce(0) { $0 + $1.count }))
            let span = segment.end - segment.start
            var offset = 0
            return pieces.enumerated().map { index, text in
                var piece = segment
                if index > 0 { piece.id = UUID() }
                piece.text = text
                piece.start = segment.start + span * Double(offset) / total
                offset += text.count
                piece.end = index == pieces.count - 1 ? segment.end : segment.start + span * Double(offset) / total
                return piece
            }
        }
    }

    /// Sentences, with any sentence that alone exceeds `room` broken into words.
    private static func pieceUnits(_ text: String, room: Int, estimate: (String) -> Int) -> [String] {
        var sentences: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if ".?!".contains(character) {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { sentences.append(current.trimmingCharacters(in: .whitespaces)) }
        return sentences.flatMap { sentence in
            estimate(sentence) > room ? sentence.split(separator: " ").map(String.init) : [sentence]
        }
    }

    /// "[04:07] Speaker 2: …" — one raw line, used for budgeting.
    static func line(_ segment: MeetingSegment, label: (MeetingSegment) -> String) -> String {
        "[\(MeetingTranscript.timestamp(segment.start))] \(label(segment)): \(segment.text)"
    }

    /// The text the model reads: one line per speaker turn.
    static func render(_ segments: [MeetingSegment], label: (MeetingSegment) -> String) -> String {
        MeetingTranscript.merged(segments).map { line($0, label: label) }.joined(separator: "\n")
    }

    /// Assigns each segment to the stored window whose span it starts in.
    /// Window i owns everything from its start up to the next window's start,
    /// so a line that finalized late still lands in a window; anything after
    /// the last window's end is the not-yet-summarised tail.
    static func membership(
        windows: [(start: TimeInterval, end: TimeInterval)],
        segments: [MeetingSegment]
    ) -> (perWindow: [[MeetingSegment]], tail: [MeetingSegment]) {
        var perWindow = Array(repeating: [MeetingSegment](), count: windows.count)
        var tail: [MeetingSegment] = []
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            guard let lastWindow = windows.last, segment.start <= lastWindow.end else {
                tail.append(segment)
                continue
            }
            // The last window whose start is at or before the segment (the
            // first window also takes anything earlier than itself).
            let index = windows.lastIndex { $0.start <= segment.start } ?? 0
            perWindow[index].append(segment)
        }
        return (perWindow, tail)
    }

    /// How much the words of a window changed between the text it was
    /// summarised from and its text now, from 0 (same words) to 1 (nothing in
    /// common). Speaker labels and timestamps are ignored: relabelling alone
    /// is handled without a model call.
    static func changeRatio(old: String, new: String) -> Double {
        let lhs = MeetingNotesCleanup.significantWords(MeetingGrounding.parse(old).map(\.text).joined(separator: " "))
        let rhs = MeetingNotesCleanup.significantWords(MeetingGrounding.parse(new).map(\.text).joined(separator: " "))
        let union = lhs.union(rhs)
        guard !union.isEmpty else { return 0 }
        return 1 - Double(lhs.intersection(rhs).count) / Double(union.count)
    }
}
