import Accelerate
import Foundation

// Pure, testable speaker-diarization logic: turning per-track speaker
// timelines into labelled transcript segments. No audio, no model, no I/O —
// those plug in on top (an acoustic diarizer on the mic track, an on-screen
// roster read for remote names). The design follows meeting-transcriber's
// dual-track approach (MIT), which maps 1:1 onto Megaphone's capture split:
//
//   system audio ("them", all remote people mixed) -> track .system, prefix R_
//   microphone  ("me" + anyone in the user's room) -> track .mic,    prefix M_
//
// Diarizing each track on its own and prefixing the labels keeps the two
// speaker spaces from colliding, so a 12-person hybrid call becomes
// R_S0…R_Sn (remote) + M_S0…M_Sn (in-room) on one merged timeline. Every
// function here is a pure value transform so it can be unit-tested in
// isolation, which is where the hard cases (overlap, gaps, solo calls) live.

/// Which captured track a diarized speaker belongs to.
enum DiarTrack: String, Codable, Sendable {
    case mic      // microphone: the user + anyone physically in the room
    case system   // system audio: the mixed remote participants
    case single   // a single undifferentiated track (no dual-track merge)
}

/// A track-scoped speaker identity. The raw `id` from a diarizer is always a
/// bare slot like "S0"; `encoded` carries the track prefix so `R_S0` (remote)
/// and `M_S0` (in-room) never clash once merged, and the round-trip is exact.
struct DiarSpeakerKey: Hashable, Comparable, Sendable {
    var track: DiarTrack
    var id: String

    var encoded: String {
        switch track {
        case .system: return "R_" + id
        case .mic: return "M_" + id
        case .single: return id
        }
    }

    init(track: DiarTrack, id: String) {
        self.track = track
        self.id = id
    }

    init(encoded: String) {
        if encoded.hasPrefix("R_") {
            self = DiarSpeakerKey(track: .system, id: String(encoded.dropFirst(2)))
        } else if encoded.hasPrefix("M_") {
            self = DiarSpeakerKey(track: .mic, id: String(encoded.dropFirst(2)))
        } else {
            self = DiarSpeakerKey(track: .single, id: encoded)
        }
    }

    static func < (lhs: DiarSpeakerKey, rhs: DiarSpeakerKey) -> Bool { lhs.encoded < rhs.encoded }
}

/// What the app knows about the far side of a call from outside the audio:
/// the calendar's (or on-screen roster's) attendees and whether the call is
/// known to be one-on-one. The diarizer's clusters are weighed against this.
struct MeetingSpeakerContext: Equatable, Sendable {
    /// Short display names of the other people on the call, never the user.
    var remoteNames: [String] = []
    /// The call is known to be one-on-one from something other than the
    /// attendee list (its title says "1:1"), even when the name is unknown.
    var knownOneOnOne = false

    /// Exactly one person is on the far side. A known attendee list wins over
    /// a "1:1" title that contradicts it.
    var hasSingleRemote: Bool {
        remoteNames.count == 1 || (remoteNames.isEmpty && knownOneOnOne)
    }

    /// That one remote person's name, when it is known.
    var singleRemoteName: String? { remoteNames.count == 1 ? remoteNames[0] : nil }
}

/// One stretch of time attributed to one speaker by a diarizer.
struct DiarSegment: Equatable, Sendable {
    var start: TimeInterval
    var end: TimeInterval
    var speaker: String
}

/// A diarizer's output for one track: who spoke when, each speaker's total
/// talk time, and optional voice embeddings for cross-session recognition.
struct DiarResult: Equatable, Sendable {
    var segments: [DiarSegment] = []
    var speakingTimes: [String: TimeInterval] = [:]
    var embeddings: [String: [Float]]?

    static let empty = DiarResult()
    var isEmpty: Bool { segments.isEmpty }
}

enum MeetingDiarizer {
    /// Longest silence that still counts as the same speaker's turn when
    /// collapsing consecutive utterances into one readable block.
    static let mergeGapThreshold: TimeInterval = 2.0

    /// A transcript segment with no overlapping speaker turn is attached to the
    /// nearest one only within this gap; past it the segment stays unlabelled
    /// rather than borrowing a speaker from across the meeting. muesli's proven
    /// value (its `nearestSpeakerMaxGapSeconds`); meeting-transcriber does
    /// unbounded nearest-gap matching, which is riskier on a long many-person
    /// call.
    static let maxFallbackGap: TimeInterval = 2.0

    /// A speaker needs this much total talk time to be considered real, used to
    /// decide whether a track actually had more than one person on it.
    static let minSignificantSpeech: TimeInterval = 5.0

    // MARK: Track merge

    /// Re-keys one track's result with its `R_`/`M_` prefix.
    static func prefixed(_ result: DiarResult, track: DiarTrack) -> DiarResult {
        func key(_ raw: String) -> String { DiarSpeakerKey(track: track, id: raw).encoded }
        var embeddings: [String: [Float]]?
        if let source = result.embeddings {
            embeddings = Dictionary(uniqueKeysWithValues: source.map { (key($0.key), $0.value) })
        }
        return DiarResult(
            segments: result.segments.map { DiarSegment(start: $0.start, end: $0.end, speaker: key($0.speaker)) },
            speakingTimes: Dictionary(uniqueKeysWithValues: result.speakingTimes.map { (key($0.key), $0.value) }),
            embeddings: embeddings
        )
    }

    /// Shifts a track's timeline by an offset (to align a mic diarization with
    /// the canonical clock when the two tracks don't share one). Talk times and
    /// embeddings are timeline-independent and pass through.
    static func shiftSegments(_ result: DiarResult, by offset: TimeInterval) -> DiarResult {
        guard offset != 0 else { return result }
        var shifted = result
        shifted.segments = result.segments.map {
            DiarSegment(start: $0.start + offset, end: $0.end + offset, speaker: $0.speaker)
        }
        return shifted
    }

    /// Prefixes both tracks and merges them into one sorted, non-colliding
    /// speaker timeline.
    static func mergeDualTrack(system: DiarResult, mic: DiarResult) -> DiarResult {
        let a = prefixed(system, track: .system)
        let b = prefixed(mic, track: .mic)
        var segments = a.segments + b.segments
        segments.sort { $0.start < $1.start }
        var speakingTimes = a.speakingTimes
        speakingTimes.merge(b.speakingTimes) { lhs, _ in lhs }
        var embeddings: [String: [Float]]?
        if a.embeddings != nil || b.embeddings != nil {
            embeddings = (a.embeddings ?? [:]).merging(b.embeddings ?? [:]) { lhs, _ in lhs }
        }
        return DiarResult(segments: segments, speakingTimes: speakingTimes, embeddings: embeddings)
    }

    // MARK: Transcript assignment

    /// Attaches a speaker label to every transcript segment by maximum temporal
    /// overlap with the diarization, falling back to the nearest turn within
    /// `maxFallbackGap`. `names` maps an encoded speaker key to a display name;
    /// absent, the raw key is used.
    static func assign(
        _ transcript: [MeetingSegment],
        diarization: DiarResult,
        names: [String: String] = [:],
        maxFallbackGap: TimeInterval = maxFallbackGap
    ) -> [MeetingSegment] {
        transcript.map { seg in
            var labelled = seg
            var bestOverlap: TimeInterval = 0
            var chosen: String?
            for d in diarization.segments {
                let overlap = max(0, min(seg.end, d.end) - max(seg.start, d.start))
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    chosen = d.speaker
                }
            }
            if bestOverlap == 0 {
                var nearest = maxFallbackGap
                for d in diarization.segments {
                    let gap: TimeInterval
                    if seg.end <= d.start { gap = d.start - seg.end }
                    else if seg.start >= d.end { gap = seg.start - d.end }
                    else { gap = 0 }
                    if gap <= nearest { nearest = gap; chosen = d.speaker }
                }
            }
            labelled.speakerLabel = chosen.map { names[$0] ?? $0 }
            return labelled
        }
    }

    /// Diarizes a full transcript: splits segments by capture track, assigns
    /// each against its own track's diarization, and returns them time-sorted.
    /// Remote ("them") segments match the system diarization, mic ("me")
    /// segments the mic diarization — never across tracks.
    static func label(
        _ transcript: [MeetingSegment],
        system: DiarResult,
        mic: DiarResult,
        names: [String: String] = [:]
    ) -> [MeetingSegment] {
        let them = transcript.filter { $0.speaker == .them }
        let me = transcript.filter { $0.speaker == .me }
        let labelledThem = assign(them, diarization: prefixed(system, track: .system), names: names)
        let labelledMe = assign(me, diarization: prefixed(mic, track: .mic), names: names)
        return (labelledThem + labelledMe).sorted { $0.start < $1.start }
    }

    /// Labels a finished meeting's transcript from both tracks' diarization
    /// and what is known about the attendees. Each track is labelled on its
    /// own (remote lines against the system diarization, the user's against
    /// the mic) and the result is time-sorted. A nil label means the track's
    /// default: "You" for the mic, "Them" (or the 1:1 name) for the far side.
    static func labelSpeakers(
        _ transcript: [MeetingSegment],
        system: DiarResult,
        mic: DiarResult,
        context: MeetingSpeakerContext
    ) -> [MeetingSegment] {
        let remote = labelRemote(transcript.filter { $0.speaker == .them }, system: system, context: context)
        let local = labelMic(transcript.filter { $0.speaker == .me }, mic: mic)
        return (remote + local).sorted { $0.start < $1.start }
    }

    /// Far-side lines: one cluster per remote voice, named from the roster
    /// when the counts line up, "Speaker N" otherwise.
    static func labelRemote(_ lines: [MeetingSegment], system: DiarResult, context: MeetingSpeakerContext) -> [MeetingSegment] {
        // One known remote person means one remote voice: every far-side line
        // is theirs. The diarizer routinely carves a single voice into several
        // clusters (tone, mic distance, network codec changes), so clustering
        // is ignored here rather than trusted over the attendee list.
        if context.hasSingleRemote { return withLabel(context.singleRemoteName, lines) }
        // Only split a track that genuinely had more than one voice.
        guard isMultiSpeaker(system.speakingTimes) else { return withLabel(nil, lines) }
        let ordered = lines.sorted { $0.start < $1.start }
        let keyed = smoothFlips(absorbPhantomSpeakers(assign(ordered, diarization: prefixed(system, track: .system))))
        // Name and number only the voices that survived the merge. Names
        // need unambiguous evidence: one known person is handled above, and
        // several are matched only when the surviving voice count equals the
        // attendee count (`preMatchRoster`'s gate); otherwise "Speaker N".
        let remoteKeys = firstAppearanceOrder(keyed)
        // A single surviving voice on a group call could be any attendee, and
        // a lone "Speaker 1" says nothing: keep the plain remote label.
        guard remoteKeys.count > 1 else { return withLabel(nil, lines) }
        let remoteTimes = lineStats(keyed).mapValues(\.speech)
        let matched = preMatchRoster(
            mapping: Dictionary(uniqueKeysWithValues: remoteKeys.map { ($0, $0) }),
            speakingTimes: remoteTimes, roster: context.remoteNames
        )
        var names: [String: String] = [:]
        for (index, key) in remoteKeys.enumerated() {
            let name = matched[key] ?? key
            names[key] = name == key ? "Speaker \(index + 1)" : name
        }
        return keyed.map { line in
            var labelled = line
            labelled.speakerLabel = line.speakerLabel.map { names[$0] ?? $0 }
            return labelled
        }
    }

    /// Mic lines: the user is "You"; another voice becomes "In-room N" only
    /// when it is substantial and distinct (`genuineInRoomKeys`). Otherwise
    /// every mic line stays the user's.
    static func labelMic(_ lines: [MeetingSegment], mic: DiarResult) -> [MeetingSegment] {
        guard isMultiSpeaker(mic.speakingTimes) else { return withLabel(nil, lines) }
        let ordered = lines.sorted { $0.start < $1.start }
        let keyed = assign(ordered, diarization: prefixed(mic, track: .mic))
        let stats = lineStats(keyed)
        guard let dominant = busiestKey(stats) else {
            return withLabel(nil, lines)
        }
        let genuine = genuineInRoomKeys(stats, dominant: dominant)
        guard !genuine.isEmpty else { return withLabel(nil, lines) }
        // Every voice that is not a genuine second person folds into the
        // user, then flips inside a turn are smoothed over the result.
        let folded = smoothFlips(keyed.map { line in
            var merged = line
            merged.speakerLabel = line.speakerLabel.map { genuine.contains($0) ? $0 : dominant }
            return merged
        })
        var names: [String: String] = [:]
        for (index, key) in firstAppearanceOrder(folded).filter(genuine.contains).enumerated() {
            names[key] = "In-room \(index + 1)"
        }
        return folded.map { line in
            var labelled = line
            labelled.speakerLabel = line.speakerLabel.map { names[$0] ?? "You" }
            return labelled
        }
    }

    // MARK: Phantom speakers

    /// A remote cluster with at most this many lines…
    static let phantomMaxLines = 5
    /// …and less than this much speech in them is a phantom: the diarizer
    /// splitting a sliver off a real voice (a laugh, a one-word answer, a
    /// codec glitch), not a person who took part. Both must hold, so a quiet
    /// participant who said a few full sentences still counts.
    static let phantomMaxSpeech: TimeInterval = 15

    /// Merges phantom clusters into the speaker of the nearest line in time on
    /// the same track (prev or next, the closer one; the earlier on a tie),
    /// since a sliver is almost always split off whoever was talking around
    /// it. Input lines carry raw keys. If every cluster is a phantom the
    /// busiest one anchors the rest. Unlabelled lines are left alone.
    static func absorbPhantomSpeakers(_ keyed: [MeetingSegment]) -> [MeetingSegment] {
        let stats = lineStats(keyed)
        var phantoms = Set(stats.filter { $0.value.lines <= phantomMaxLines && $0.value.speech < phantomMaxSpeech }.keys)
        if phantoms.count == stats.count, let busiest = busiestKey(stats) { phantoms.remove(busiest) }
        guard !phantoms.isEmpty else { return keyed }
        let anchors = keyed.filter { $0.speakerLabel.map { !phantoms.contains($0) } ?? false }
        guard !anchors.isEmpty else { return keyed }
        return keyed.map { line in
            guard let key = line.speakerLabel, phantoms.contains(key) else { return line }
            var nearest: (gap: TimeInterval, start: TimeInterval, key: String?) = (.infinity, .infinity, nil)
            for anchor in anchors {
                let gap = max(0, anchor.start - line.end, line.start - anchor.end)
                if (gap, anchor.start) < (nearest.gap, nearest.start) { nearest = (gap, anchor.start, anchor.speakerLabel) }
            }
            var merged = line
            merged.speakerLabel = nearest.key ?? key
            return merged
        }
    }

    /// The key with the most line speech (ties broken by key, so it is stable).
    static func busiestKey(_ stats: [String: LineStats]) -> String? {
        stats.max { ($0.value.speech, $1.key) < ($1.value.speech, $0.key) }?.key
    }

    // MARK: Turn smoothing

    /// Two lines closer than this belong to one stretch of talk; a speaker
    /// change inside it is suspect. A flip caused by diarizer and line
    /// boundaries not lining up has no pause at all, while a real hand-over
    /// between people usually leaves a longer one.
    static let flipMaxGap: TimeInterval = 1.0
    /// A voice with this much line speech on its track is a real participant,
    /// so its short replies inside someone else's run are kept as replies.
    static let substantialSpeech: TimeInterval = 30

    /// Removes label flips inside one speaker's turn. Input is one track's
    /// lines with raw keys. A line B between lines of speaker A goes to A when
    /// B is a fragment (`fragmentMaxWords`) under `flipMaxGap` after A, and
    /// either
    /// - it continues A's sentence: A's line has no closing punctuation and B
    ///   starts lowercase ("…move the" / "launch date back"), or
    /// - A resumes under `flipMaxGap` after it (A, B, A) and B's voice is
    ///   minor on this track, or A's sentence was left unfinished.
    /// A quick exchange between two substantial voices ("Did you ship it?" /
    /// "Yes." / "Great.") is left alone: A finished, B is a real participant.
    /// Decisions read the original labels, so one fix never cascades.
    static func smoothFlips(_ keyed: [MeetingSegment]) -> [MeetingSegment] {
        let stats = lineStats(keyed)
        var result = keyed
        for i in keyed.indices.dropFirst() {
            let previous = keyed[i - 1], line = keyed[i]
            guard let a = previous.speakerLabel, let b = line.speakerLabel, a != b,
                  line.start - previous.end < flipMaxGap,
                  wordCount(line.text) <= fragmentMaxWords else { continue }
            let unfinished = isUnfinishedSentence(previous.text)
            let continues = unfinished && startsLowercase(line.text)
            let resumes = i + 1 < keyed.count && keyed[i + 1].speakerLabel == a && keyed[i + 1].start - line.end < flipMaxGap
            let minor = (stats[b]?.speech ?? 0) < substantialSpeech
            if continues || (resumes && (minor || unfinished)) { result[i].speakerLabel = a }
        }
        return result
    }

    /// No sentence-ending punctuation at the end (closing quotes and brackets
    /// ignored): the speaker was cut mid-sentence by the line split.
    static func isUnfinishedSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'”’)]")))
        guard let last = trimmed.last else { return false }
        return !".?!…".contains(last)
    }

    static func startsLowercase(_ text: String) -> Bool {
        text.first { $0.isLetter }?.isLowercase ?? false
    }

    // MARK: In-room gate

    /// A second mic voice needs this much of its own speech to be a person.
    /// Half a minute is a couple of real contributions; the diarizer's stray
    /// second clusters (backchannels, breaths, far-side bleed) rarely reach it.
    static let inRoomMinSpeech: TimeInterval = 30
    /// …and this share of all mic-track speech. Someone really in the room
    /// with the user takes a real part of the conversation; speaker bleed and
    /// a split-off slice of the user's own voice do not.
    static let inRoomMinShare = 0.15
    /// A line of at most this many words is a fragment ("yeah", "so I think
    /// this"). A cluster made mostly of fragments is the user's own
    /// interjections split off by tone, not another person.
    static let fragmentMaxWords = 5

    /// What one speaker key holds on one track, measured on the transcript
    /// lines it was assigned (what the reader will actually see).
    struct LineStats: Equatable {
        var lines = 0
        var fragments = 0
        var speech: TimeInterval = 0
    }

    static func lineStats(_ keyed: [MeetingSegment]) -> [String: LineStats] {
        var stats: [String: LineStats] = [:]
        for line in keyed {
            guard let key = line.speakerLabel else { continue }
            stats[key, default: LineStats()].lines += 1
            stats[key, default: LineStats()].speech += max(0, line.end - line.start)
            if wordCount(line.text) <= fragmentMaxWords { stats[key, default: LineStats()].fragments += 1 }
        }
        return stats
    }

    /// The non-dominant mic voices that are substantial and distinct enough to
    /// be shown as another person in the room: at least `inRoomMinSpeech` of
    /// speech, at least `inRoomMinShare` of the mic track, and fewer than half
    /// of their lines fragments. A diarizer's small second mic cluster is far
    /// more often bleed or the user than a colleague, so the bar is high.
    static func genuineInRoomKeys(_ stats: [String: LineStats], dominant: String) -> Set<String> {
        let total = stats.values.reduce(0) { $0 + $1.speech }
        guard total > 0 else { return [] }
        return Set(stats.filter { key, s in
            key != dominant
                && s.speech >= inRoomMinSpeech
                && s.speech / total >= inRoomMinShare
                && s.fragments * 2 < s.lines
        }.keys)
    }

    /// Speaker keys in the order they first speak.
    static func firstAppearanceOrder(_ keyed: [MeetingSegment]) -> [String] {
        var seen = Set<String>()
        return keyed.sorted { $0.start < $1.start }.compactMap(\.speakerLabel).filter { seen.insert($0).inserted }
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    private static func withLabel(_ label: String?, _ lines: [MeetingSegment]) -> [MeetingSegment] {
        lines.map { var line = $0; line.speakerLabel = label; return line }
    }

    /// Collapses consecutive same-speaker utterances into one block, joining
    /// their text, when the silence between them is within `mergeGapThreshold`.
    /// Segments are compared by `speakerLabel` (falling back to the track), so
    /// run this after `label`.
    static func mergeConsecutive(_ segments: [MeetingSegment]) -> [MeetingSegment] {
        guard var current = segments.first else { return [] }
        func identity(_ s: MeetingSegment) -> String { s.speakerLabel ?? s.speaker.rawValue }
        var merged: [MeetingSegment] = []
        for seg in segments.dropFirst() {
            let gap = seg.start - current.end
            if identity(seg) == identity(current), gap <= mergeGapThreshold {
                current.end = seg.end
                current.text = current.text + " " + seg.text
            } else {
                merged.append(current)
                current = seg
            }
        }
        merged.append(current)
        return merged
    }

    // MARK: Multi-speaker gate

    /// The speaker keys on a track with at least `minSeconds` of talk time —
    /// i.e. the people who really spoke, not a stray fragment.
    static func significantSpeakers(
        _ speakingTimes: [String: TimeInterval],
        minSeconds: TimeInterval = minSignificantSpeech
    ) -> Set<String> {
        Set(speakingTimes.filter { $0.value >= minSeconds }.keys)
    }

    /// Whether a track genuinely had more than one person. A solo call must not
    /// manufacture speakers from noise, so unless at least two speakers clear
    /// the talk-time bar the track is treated as one voice. (muesli's gate.)
    static func isMultiSpeaker(
        _ speakingTimes: [String: TimeInterval],
        minSeconds: TimeInterval = minSignificantSpeech
    ) -> Bool {
        significantSpeakers(speakingTimes, minSeconds: minSeconds).count > 1
    }

    // MARK: Naming

    /// Accepts a recognised name only when the closest voice match clears the
    /// distance threshold AND beats the runner-up by the confidence margin;
    /// otherwise keeps the raw label so a weak match never mislabels a person.
    /// (meeting-transcriber's SpeakerMatcher gate.) `candidates` are
    /// (name, cosineDistance) sorted nearest-first.
    static func acceptedName(
        candidates: [(name: String, distance: Float)],
        threshold: Float = 0.40,
        confidenceMargin: Float = 0.10,
        fallback: String
    ) -> String {
        guard let best = candidates.first, best.distance < threshold else { return fallback }
        let runnerUp = candidates.count > 1 ? candidates[1].distance : .greatestFiniteMagnitude
        return (runnerUp - best.distance >= confidenceMargin) ? best.name : fallback
    }

    /// Assigns roster names to still-unnamed speaker labels, but only when the
    /// counts match exactly, pairing the busiest speaker with the first name.
    /// A pure heuristic bridge from an on-screen/AX roster to diarizer slots;
    /// when counts disagree it changes nothing rather than guess. Returns the
    /// updated label→name mapping.
    static func preMatchRoster(
        mapping: [String: String],
        speakingTimes: [String: TimeInterval],
        roster: [String]
    ) -> [String: String] {
        let unnamed = mapping.filter { $0.key == $0.value }.keys   // label maps to itself = unnamed
        let used = Set(mapping.values)
        let available = roster.filter { !used.contains($0) }
        guard !unnamed.isEmpty, unnamed.count == available.count else { return mapping }
        let ordered = unnamed.sorted { (speakingTimes[$0] ?? 0) > (speakingTimes[$1] ?? 0) }
        var updated = mapping
        for (label, name) in zip(ordered, available) { updated[label] = name }
        return updated
    }

    /// A friendly default label for a raw diarizer key, used until a real name
    /// is known: the dominant mic voice is "You", other mic voices are
    /// "In-room N", remote voices are "Speaker N".
    static func displayName(for encodedKey: String, dominantMicKey: String?) -> String {
        let key = DiarSpeakerKey(encoded: encodedKey)
        switch key.track {
        case .mic:
            if let dominant = dominantMicKey, encodedKey == dominant { return "You" }
            return "In-room " + slotNumber(key.id)
        case .system:
            return "Speaker " + slotNumber(key.id)
        case .single:
            return encodedKey
        }
    }

    /// "S0" -> "1", "S3" -> "4"; any non-slot id passes through.
    private static func slotNumber(_ id: String) -> String {
        guard id.hasPrefix("S"), let n = Int(id.dropFirst()) else { return id }
        return String(n + 1)
    }
}

/// Online cosine-centroid speaker clustering (FluidAudio `SpeakerManager`):
/// L2-normalize each embedding, assign to the nearest centroid within the
/// threshold or start a new speaker, and fold accepted embeddings into the
/// centroid with an EMA. Pure and deterministic.
struct SpeakerClusters {
    private var centroids: [[Float]] = []
    private let assignThreshold: Float
    private let updateThreshold: Float
    private let alpha: Float

    init(assignThreshold: Float = 0.65, updateThreshold: Float = 0.45, alpha: Float = 0.9) {
        self.assignThreshold = assignThreshold
        self.updateThreshold = updateThreshold
        self.alpha = alpha
    }

    mutating func assign(_ embedding: [Float], duration: Float) -> Int {
        let vector = Self.l2Normalized(embedding)
        var bestIndex = -1
        var bestDistance = Float.greatestFiniteMagnitude
        for (index, centroid) in centroids.enumerated() {
            let distance = Self.cosineDistance(vector, centroid)
            if distance < bestDistance { bestDistance = distance; bestIndex = index }
        }
        if bestIndex >= 0, bestDistance < assignThreshold {
            if bestDistance < updateThreshold {
                var updated = centroids[bestIndex]
                for i in 0..<updated.count { updated[i] = alpha * updated[i] + (1 - alpha) * vector[i] }
                centroids[bestIndex] = Self.l2Normalized(updated)
            }
            return bestIndex
        }
        centroids.append(vector)
        return centroids.count - 1
    }

    static func l2Normalized(_ v: [Float]) -> [Float] {
        var norm: Float = 0
        vDSP_svesq(v, 1, &norm, vDSP_Length(v.count))
        let scale = norm > 0 ? 1 / norm.squareRoot() : 0
        return v.map { $0 * scale }
    }

    static func cosineDistance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return 1 - max(-1, min(1, dot))   // a, b are unit vectors
    }
}
