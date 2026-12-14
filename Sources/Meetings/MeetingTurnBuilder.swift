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
        let spans = fillingGaps(zip(starts, ends).map { start, end in
            start.map { Span(start: $0, end: max($0, end ?? $0)) }
        })
        return MeetingWordTimings(
            words: words,
            starts: spans.map { offset($0.start, from: segmentStart) },
            ends: spans.map { offset($0.end, from: segmentStart) }
        )
    }

    /// Gives each missing span an even share of the gap between its nearest
    /// known neighbours. A leading run starts at `lower` (default: the first
    /// known start) and a trailing run ends at `upper` (default: the last
    /// known end). At least one span must be known.
    private static func fillingGaps(_ spans: [Span?], lower: TimeInterval? = nil, upper: TimeInterval? = nil) -> [Span] {
        var filled = spans
        var index = 0
        while index < filled.count {
            guard filled[index] == nil else { index += 1; continue }
            var next = index
            while next < filled.count, filled[next] == nil { next += 1 }
            let previousEnd = index > 0 ? filled[index - 1]?.end : nil
            let nextStart = next < filled.count ? filled[next]?.start : nil
            let from = previousEnd ?? min(lower ?? nextStart ?? 0, nextStart ?? 0)
            let to = nextStart ?? max(from, upper ?? from)
            let share = max(0, to - from) / Double(next - index)
            for k in index..<next {
                filled[k] = Span(start: from + share * Double(k - index), end: from + share * Double(k - index + 1))
            }
            index = next
        }
        return filled.map { $0! }
    }

    private static func offset(_ time: TimeInterval, from origin: TimeInterval) -> TimeInterval {
        (max(0, time - origin) * 100).rounded() / 100
    }

    // MARK: Word spans

    /// A stretch of meeting time.
    struct Span: Equatable {
        var start: TimeInterval
        var end: TimeInterval
    }

    /// When each whitespace-separated word of the segment's current text was
    /// said. With word timings, each word takes the time of its twin in the
    /// recogniser's wording (matched in order, so cleanup and corrections
    /// that dropped or changed a word don't shift the rest) and an unmatched
    /// word fills the gap between its neighbours. Without them, words share
    /// the segment's time in proportion to their length.
    static func wordSpans(_ segment: MeetingSegment) -> [Span] {
        wordSpans(segment, words: words(of: segment.text))
    }

    private static func words(of text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func wordSpans(_ segment: MeetingSegment, words: [String]) -> [Span] {
        guard !words.isEmpty else { return [] }
        let end = max(segment.start, segment.end)
        guard let timing = segment.wordTimings, timing.isUsable else {
            return proportionalSpans(words, start: segment.start, end: end)
        }
        let current = words.map(normalized)
        let original = timing.words.map(normalized)
        let pairs = current == original ? Array(zip(current.indices, current.indices)) : matchInOrder(current, original)
        guard !pairs.isEmpty else { return proportionalSpans(words, start: segment.start, end: end) }

        var spans = [Span?](repeating: nil, count: words.count)
        for (word, twin) in pairs {
            let start = segment.start + timing.starts[twin]
            spans[word] = Span(start: start, end: max(start, segment.start + timing.ends[twin]))
        }
        // Unmatched words share the gap between the matched words around them.
        return fillingGaps(spans, lower: segment.start, upper: end)
    }

    /// Each word's share of the time is its length plus the space after it.
    private static func proportionalSpans(_ words: [String], start: TimeInterval, end: TimeInterval) -> [Span] {
        let weights = words.map { Double($0.count + 1) }
        let total = weights.reduce(0, +)
        let duration = end - start
        var spans: [Span] = []
        var used = 0.0
        for weight in weights {
            spans.append(Span(start: start + duration * used / total, end: start + duration * (used + weight) / total))
            used += weight
        }
        return spans
    }

    /// Lowercased letters and digits: "Friday." and "friday" are one word.
    static func normalized(_ word: String) -> String {
        String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Index pairs of the longest in-order match between two word lists,
    /// ignoring words that are only punctuation.
    private static func matchInOrder(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        guard !a.isEmpty, !b.isEmpty, a.count * b.count <= 250_000 else { return [] }
        var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = !a[i].isEmpty && a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if !a[i].isEmpty, a[i] == b[j] {
                pairs.append((i, j)); i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }

    // MARK: Turns

    struct Settings: Equatable {
        /// A pause longer than this within one speaker ends their paragraph.
        /// Recognised speech runs on with gaps well under a second between
        /// words and between sentences said in one breath; a silence over
        /// ~1.2 s is a held pause where a reader expects a fresh line and
        /// timestamp. Shorter thresholds cut ordinary sentence breaths apart;
        /// longer ones fuse separate thoughts.
        var pauseGap: TimeInterval = 1.2
        /// A piece shorter than this many words ("Okay.", "Probably.") is
        /// kept with its own speaker's neighbouring speech across a pause up
        /// to `fragmentMergeGap`, and so is a sentence cut off mid-way by a
        /// hesitation, instead of standing alone as its own line.
        var fragmentWords = 4
        var fragmentMergeGap: TimeInterval = 4
        /// Paragraphs break at the first sentence end past `targetParagraphWords`,
        /// and before a sentence that would take them past `maxParagraphWords`.
        var targetParagraphWords = 60
        var maxParagraphWords = 90
        /// The longest run of acknowledgements ("Okay. Yeah, makes sense.") treated
        /// as a backchannel rather than a turn.
        var backchannelMaxWords = 6
        /// A backchannel is moved out of the other speaker's speech only when
        /// that speaker carries on within this long; after a longer silence
        /// it was a reply in its own right and stays where it was said.
        var resumeGap: TimeInterval = 5
    }

    private struct Key: Hashable {
        var track: MeetingSpeaker
        var label: String?
    }

    private struct Token {
        var text: String
        var start: TimeInterval
        var end: TimeInterval
        /// Sort time between tracks: the word's own start when it was timed;
        /// otherwise its segment's start, so an untimed segment stays one
        /// block, as it always has.
        var order: TimeInterval
        /// Index of the source segment.
        var source: Int
    }

    private enum Kind { case speech, backchannel, noise }

    /// A sentence (or a whole backchannel) from one speaker.
    private struct Unit {
        var key: Key
        var tokens: [Token]
        var kind: Kind
        /// First unit after a pause, and the word count of everything said
        /// before the next pause.
        var opensUtterance: Bool
        var utteranceWords: Int
        var sequence: Int

        var start: TimeInterval { tokens[0].start }
        var end: TimeInterval { tokens.map(\.end).max() ?? start }
        var order: TimeInterval { tokens[0].order }
        var asksQuestion: Bool { tokens.last.map { MeetingTurnBuilder.trimmedEnd($0.text).hasSuffix("?") } ?? false }
    }

    private struct Line {
        var key: Key
        var tokens: [Token]
        /// A backchannel held back until the other speaker's turn ended.
        var deferred: Bool
        /// The timestamp shown, when it isn't the first word's.
        var stamp: TimeInterval?

        var start: TimeInterval { stamp ?? tokens[0].start }
    }

    /// Builds readable turns from both tracks' segments:
    ///
    /// - one speaker's speech continues across segment boundaries and short
    ///   pauses, and ends on a change of speaker or a pause over `pauseGap`;
    /// - a backchannel ("Yeah.", "Right.") said while the other speaker is
    ///   mid-flow doesn't split their speech: it waits until their turn
    ///   ends, repeats collapsed, and leads into the backchannel speaker's
    ///   own reply when that comes next. One said after a question is an
    ///   answer and stays where it was said;
    /// - non-lexical noise ("Mm.", "Mm-hmm.") is left out;
    /// - long speech breaks into paragraphs at sentence ends, each with its
    ///   own timestamp;
    /// - tracks interleave by time (by word when word timings exist), ties
    ///   broken by track (the user first), then label, then input order.
    ///
    /// The input is never modified; this only shapes what a reader sees.
    static func turns(_ segments: [MeetingSegment], settings: Settings = Settings()) -> [MeetingSegment] {
        let units = answeringNoiseKept(sortedUnits(segments, settings: settings))

        // Backchannels said while another speaker is mid-flow are held back.
        var held: [Int: [Int]] = [:]
        var isHeld = Set<Int>()
        for index in units.indices where units[index].kind == .backchannel {
            guard let before = units[..<index].lastIndex(where: { $0.kind == .speech }),
                  let after = units[(index + 1)...].firstIndex(where: { $0.kind == .speech }) else { continue }
            let (previous, next, unit) = (units[before], units[after], units[index])
            guard previous.key == next.key, previous.key != unit.key, !previous.asksQuestion,
                  next.start - previous.end <= settings.resumeGap else { continue }
            held[before, default: []].append(index)
            isHeld.insert(index)
        }

        var lines: [Line] = []
        var paragraph: Line?
        // Held backchannels wait for the end of the speaker's whole turn, so
        // a long monologue isn't chopped up by a "Yeah" between paragraphs.
        var waiting: [Int] = []
        func close() {
            if let open = paragraph { lines.append(open) }
            paragraph = nil
        }
        func flushWaiting() {
            // Shown after the turn they were said in, so stamped no earlier
            // than its last paragraph: timestamps never run backwards.
            let after = lines.last?.start ?? -.infinity
            lines += heldLines(waiting.map { units[$0] }).map { line in
                var line = line
                line.stamp = max(line.start, after)
                return line
            }
            waiting = []
        }

        for index in units.indices where !isHeld.contains(index) {
            let unit = units[index]
            for (pieceIndex, piece) in pieces(of: unit, settings: settings).enumerated() {
                guard var open = paragraph, open.key == unit.key else {
                    close()
                    flushWaiting()
                    paragraph = Line(key: unit.key, tokens: piece, deferred: false)
                    continue
                }
                let words = open.tokens.count
                let gap = piece[0].start - (open.tokens.map(\.end).max() ?? piece[0].start)
                let fragment = words < settings.fragmentWords
                    || (pieceIndex == 0 && unit.opensUtterance && unit.utteranceWords < settings.fragmentWords)
                let midSentence = !endsSentence(open.tokens[open.tokens.count - 1].text)
                let paused = gap > settings.pauseGap
                    && !(gap <= settings.fragmentMergeGap && (fragment || midSentence))
                let full = words >= settings.targetParagraphWords || words + piece.count > settings.maxParagraphWords
                if paused || full {
                    close()
                    paragraph = Line(key: unit.key, tokens: piece, deferred: false)
                } else {
                    open.tokens += piece
                    paragraph = open
                }
            }
            waiting += held[index] ?? []
        }
        close()
        flushWaiting()

        // A held-back backchannel leads into its speaker's own next turn.
        var merged: [Line] = []
        for line in lines {
            if let last = merged.last, last.deferred, last.key == line.key {
                // The same acknowledgement again adds nothing.
                let words = line.tokens.map(\.text)
                if classify(words, maxBackchannelWords: settings.backchannelMaxWords) == .backchannel,
                   phrases(last.tokens).isSuperset(of: phrases(line.tokens)) {
                    continue
                }
                // Stamped when the speaker actually started talking.
                merged[merged.count - 1] = Line(key: line.key, tokens: last.tokens + line.tokens,
                                                deferred: line.deferred, stamp: line.start)
            } else {
                merged.append(line)
            }
        }
        return segmentsForLines(merged, from: segments)
    }

    /// Noise is left out unless it answers another speaker's question
    /// ("Did you send it?" / "Uh-huh."): then it is that speaker's answer
    /// and is kept like any other acknowledgement.
    private static func answeringNoiseKept(_ units: [Unit]) -> [Unit] {
        var kept: [Unit] = []
        for unit in units {
            guard unit.kind == .noise else { kept.append(unit); continue }
            guard let previous = kept.last, previous.kind == .speech, previous.key != unit.key,
                  previous.asksQuestion else { continue }
            var answer = unit
            answer.kind = .backchannel
            kept.append(answer)
        }
        return kept
    }

    /// Every speaker's words, cut into sentences, backchannels and noise, in
    /// reading order.
    private static func sortedUnits(_ segments: [MeetingSegment], settings: Settings) -> [Unit] {
        var streams: [Key: [Token]] = [:]
        var keys: [Key] = []
        let ordered = segments.indices.sorted { (segments[$0].start, $0) < (segments[$1].start, $1) }
        for index in ordered {
            let segment = segments[index]
            let words = words(of: segment.text)
            guard !words.isEmpty else { continue }
            let timed = segment.wordTimings?.isUsable == true
            let key = Key(track: segment.speaker, label: segment.speakerLabel)
            if streams[key] == nil { keys.append(key) }
            var stream = streams[key] ?? []
            for (word, span) in zip(words, wordSpans(segment, words: words)) {
                // Keep each speaker's own words in order even if two of their
                // segments overlap.
                let floor = stream.last?.start ?? -.infinity
                let start = max(span.start, floor)
                let order = max(timed ? span.start : segment.start, stream.last?.order ?? -.infinity)
                stream.append(Token(text: word, start: start, end: max(span.end, start), order: order, source: index))
            }
            streams[key] = stream
        }

        var units: [Unit] = []
        for key in keys {
            var utterances: [[Token]] = []
            for token in streams[key] ?? [] {
                if let last = utterances.last?.last, token.start - last.end <= settings.pauseGap {
                    utterances[utterances.count - 1].append(token)
                } else {
                    utterances.append([token])
                }
            }
            for utterance in utterances {
                let kind = classify(utterance.map(\.text), maxBackchannelWords: settings.backchannelMaxWords)
                switch kind {
                case .noise, .backchannel:
                    units.append(Unit(key: key, tokens: utterance, kind: kind, opensUtterance: true,
                                      utteranceWords: utterance.count, sequence: units.count))
                case .speech:
                    var sentence: [Token] = []
                    var opens = true
                    for (position, token) in utterance.enumerated() {
                        sentence.append(token)
                        guard endsSentence(token.text) || position == utterance.count - 1 else { continue }
                        // "Mm." on its own inside longer speech is noise too.
                        if classify(sentence.map(\.text), maxBackchannelWords: settings.backchannelMaxWords) == .noise {
                            sentence = []
                            continue
                        }
                        units.append(Unit(key: key, tokens: sentence, kind: .speech, opensUtterance: opens,
                                          utteranceWords: utterance.count, sequence: units.count))
                        sentence = []
                        opens = false
                    }
                }
            }
        }
        return units.sorted { a, b in
            (a.order, a.key.track == .me ? 0 : 1, a.key.label ?? "", a.sequence)
                < (b.order, b.key.track == .me ? 0 : 1, b.key.label ?? "", b.sequence)
        }
    }

    /// A unit as paragraph-sized pieces: a run-on sentence longer than the
    /// cap is cut into even pieces, each at a comma or the longest pause
    /// near the even cut when there is one.
    private static func pieces(of unit: Unit, settings: Settings) -> [[Token]] {
        let tokens = unit.tokens
        guard tokens.count > settings.maxParagraphWords else { return [tokens] }
        let count = Int((Double(tokens.count) / Double(settings.targetParagraphWords)).rounded(.up))
        let size = Double(tokens.count) / Double(count)
        var cuts: [Int] = []
        for k in 1..<count {
            let ideal = Int((size * Double(k)).rounded())
            let lower = max((cuts.last ?? 0) + 1, ideal - 10), upper = min(tokens.count - 1, ideal + 10)
            guard lower <= upper else { cuts.append(max(ideal, (cuts.last ?? 0) + 1)); continue }
            let window = lower...upper
            let comma = window.filter { trimmedEnd(tokens[$0 - 1].text).hasSuffix(",") }
                .min { abs($0 - ideal) < abs($1 - ideal) }
            let pause = window.max { tokens[$0].start - tokens[$0 - 1].end < tokens[$1].start - tokens[$1 - 1].end }
            let longest = pause.map { tokens[$0].start - tokens[$0 - 1].end } ?? 0
            cuts.append(comma ?? (longest > 0.3 ? pause! : ideal))
        }
        var result: [[Token]] = []
        var from = 0
        for cut in cuts + [tokens.count] where cut > from {
            result.append(Array(tokens[from..<cut]))
            from = cut
        }
        return result
    }

    /// Held-back backchannels, one line per speaker in order of first
    /// appearance, repeats collapsed ("Yeah. Yeah." reads as "Yeah.").
    private static func heldLines(_ units: [Unit]) -> [Line] {
        var lines: [Line] = []
        var said: [Key: Set<String>] = [:]
        for unit in units {
            let new = phrases(unit.tokens)
            guard !said[unit.key, default: []].isSuperset(of: new) else { continue }
            said[unit.key, default: []].formUnion(new)
            if let index = lines.firstIndex(where: { $0.key == unit.key }) {
                lines[index].tokens += unit.tokens
            } else {
                lines.append(Line(key: unit.key, tokens: unit.tokens, deferred: true))
            }
        }
        return lines
    }

    /// The normalized sentences in some words: "Yeah. Right, okay." →
    /// {"yeah", "right okay"}.
    private static func phrases(_ tokens: [Token]) -> Set<String> {
        var result = Set<String>()
        var current: [String] = []
        for token in tokens {
            let plain = normalized(token.text)
            if !plain.isEmpty { current.append(plain) }
            if endsSentence(token.text), !current.isEmpty {
                result.insert(current.joined(separator: " "))
                current = []
            }
        }
        if !current.isEmpty { result.insert(current.joined(separator: " ")) }
        return result
    }

    private static func segmentsForLines(_ lines: [Line], from segments: [MeetingSegment]) -> [MeetingSegment] {
        var used = Set<UUID>()
        var previousStamp = -TimeInterval.infinity
        return lines.compactMap { line in
            guard let first = line.tokens.first else { return nil }
            // An untimed result is shown whole, before a reply said part-way
            // through it, so a later paragraph of it can carry a later time
            // than that reply. Shown timestamps never run backwards.
            let start = max(line.start, previousStamp)
            previousStamp = start
            var id = segments[first.source].id
            var salt: UInt8 = 0
            while !used.insert(id).inserted {
                salt &+= 1
                var bytes = id.uuid
                bytes.15 ^= salt
                bytes.14 &+= 1
                id = UUID(uuid: bytes)
            }
            return MeetingSegment(
                id: id,
                speaker: line.key.track,
                start: start,
                end: max(start, line.tokens.map(\.end).max() ?? start),
                text: line.tokens.map(\.text).joined(separator: " "),
                speakerLabel: line.key.label
            )
        }
    }

    // MARK: Words

    /// Sounds with no words in them. Dropped from the readable transcript
    /// when that is all an utterance holds.
    private static let noise: Set<String> = [
        "hm", "hmm", "hmmm", "mm", "mmm", "mmmm", "mhm", "mmhm", "mmhmm", "mhmm",
        "uhhuh", "uhuh", "umhum", "umhm", "uh", "uhh", "um", "umm", "er", "erm", "ah", "ahh", "eh", "huh",
    ]

    /// Acknowledgements, normalized ("that's right" → ["thats", "right"]).
    private static let acknowledgements: [[String]] = [
        "yeah", "yea", "ya", "yah", "yep", "yup", "yes", "okay", "ok", "kay", "right", "sure", "alright",
        "cool", "nice", "great", "exactly", "totally", "true", "correct", "absolutely", "definitely",
        "perfect", "awesome", "wow", "oh", "agreed", "indeed", "gotcha", "fine", "good",
        "got it", "i see", "makes sense", "that makes sense", "sounds good", "fair enough", "of course",
        "thats right", "thats true", "for sure", "all right", "very good", "very nice",
    ].map { $0.split(separator: " ").map(String.init) }.sorted { $0.count > $1.count }

    private static func classify(_ words: [String], maxBackchannelWords: Int) -> Kind {
        if let last = words.last, trimmedEnd(last).hasSuffix("?") { return .speech }
        let plain = words.map(normalized).filter { !$0.isEmpty }
        guard !plain.isEmpty else { return .noise }
        if plain.allSatisfy(noise.contains) { return .noise }
        guard words.count <= maxBackchannelWords else { return .speech }
        var index = 0
        while index < plain.count {
            if noise.contains(plain[index]) { index += 1; continue }
            guard let phrase = acknowledgements.first(where: { Array(plain[index...].prefix($0.count)) == $0 }) else {
                return .speech
            }
            index += phrase.count
        }
        return .backchannel
    }

    /// A word that ends a sentence: "done.", "really?", "now!" or "so…",
    /// also behind a closing quote or bracket.
    private static func endsSentence(_ word: String) -> Bool {
        guard let last = trimmedEnd(word).last else { return false }
        return ".?!…".contains(last)
    }

    private static func trimmedEnd(_ word: String) -> String {
        var word = Substring(word)
        while let last = word.last, "\"'”’)]".contains(last) { word = word.dropLast() }
        return String(word)
    }
}
