import AVFoundation
import Foundation
import os

private let meetingRecorderLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "MeetingRecorder")

/// Runs meeting notes end to end, set-and-forget:
///
/// 1. `MeetingActivityMonitor` notices a call app holding the microphone.
/// 2. Native call apps start recording automatically; a browser starts only
///    when a calendar event with a meeting link is happening, otherwise the
///    user gets a one-tap prompt.
/// 3. The mic ("You") and the call's system audio ("Them") stream into two
///    on-device transcription tracks; every few minutes the newest transcript
///    is folded into rolling notes, and everything is saved as it goes.
/// 4. When the call app lets go of the mic the meeting ends, the final notes
///    are written in seconds, the title is upgraded if it was generic, and the
///    Markdown lands in the notes folder.
@MainActor
final class MeetingRecorder: ObservableObject {
    static let shared = MeetingRecorder()

    enum Phase: Equatable {
        case idle
        case recording
        case finishing
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var current: MeetingRecord?
    /// What the user types in the notepad during the call.
    @Published var notepad: String = "" {
        didSet { current?.userNotes = notepad }
    }
    /// In-progress (not yet final) speech, for live captions.
    @Published private(set) var liveCaption: String = ""
    /// A detected call waiting for the user to say "take notes".
    @Published private(set) var prompt: MeetingApp?
    /// A meeting whose notes just finished, for the "notes ready" toast.
    @Published private(set) var justFinished: MeetingRecord?
    @Published private(set) var lastError: String?
    /// The previous meeting in this series, shown as a "last time" brief.
    @Published private(set) var lastTime: MeetingRecord?
    /// Streaming "catch me up" text for the current meeting.
    @Published private(set) var catchUp: String = ""
    @Published private(set) var isCatchingUp = false
    /// True while the final notes are streaming in.
    @Published private(set) var isWritingNotes = false
    /// 0…1 loudness of the call (both sides), for the notepad's level bars.
    @Published private(set) var audioLevel: Float = 0

    // MARK: Settings

    static let autoDetectKey = "meetings_auto_detect"
    static let autoStartKey = "meetings_auto_start"
    static let showNotepadKey = "meetings_show_notepad"

    static let enabledKey = "meetings_enabled"

    /// The master switch for meeting notes. Off means no call detection, no
    /// prompts, no notepad, and no dashboard tile; saved meetings stay
    /// browsable.
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            objectWillChange.send()
            if newValue {
                if autoDetect { monitor.start() }
                primePermissionsOnce()
            } else {
                monitor.stop()
                prompt = nil
                if phase == .recording { stop() }
            }
        }
    }

    /// Watch for calls at all.
    var autoDetect: Bool {
        get { UserDefaults.standard.object(forKey: Self.autoDetectKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.autoDetectKey)
            objectWillChange.send()
            newValue && isEnabled ? monitor.start() : monitor.stop()
        }
    }

    /// Record detected calls without asking.
    var autoStart: Bool {
        get { UserDefaults.standard.object(forKey: Self.autoStartKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.autoStartKey)
            objectWillChange.send()
        }
    }

    enum StartMode: String, CaseIterable {
        case automatic, ask, off

        var title: String {
            switch self {
            case .automatic: return "Take notes automatically"
            case .ask: return "Ask me first"
            case .off: return "Do nothing"
            }
        }
    }

    /// What happens when a call starts (combines detection and auto-start).
    var startMode: StartMode {
        get { !autoDetect ? .off : (autoStart ? .automatic : .ask) }
        set {
            autoStart = newValue == .automatic
            autoDetect = newValue != .off
        }
    }

    static let disabledAppsKey = "meetings_disabled_apps"
    static let liveCaptionsKey = "meetings_live_captions"
    static let useCalendarKey = "meetings_use_calendar"
    static let defaultTemplateKey = "meetings_default_template"

    /// Call apps the user doesn't want notes for.
    var disabledAppIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.disabledAppsKey) ?? []) }
        set {
            UserDefaults.standard.set(Array(newValue).sorted(), forKey: Self.disabledAppsKey)
            objectWillChange.send()
        }
    }

    var showNotepad: Bool {
        get { UserDefaults.standard.object(forKey: Self.showNotepadKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.showNotepadKey); objectWillChange.send() }
    }

    var liveCaptions: Bool {
        get { UserDefaults.standard.object(forKey: Self.liveCaptionsKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: Self.liveCaptionsKey); objectWillChange.send() }
    }

    /// Title meetings and list attendees from the calendar.
    var useCalendar: Bool {
        get { UserDefaults.standard.object(forKey: Self.useCalendarKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.useCalendarKey); objectWillChange.send() }
    }

    /// nil means "pick from the meeting title".
    var defaultTemplate: MeetingTemplate? {
        get { UserDefaults.standard.string(forKey: Self.defaultTemplateKey).flatMap(MeetingTemplate.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: Self.defaultTemplateKey); objectWillChange.send() }
    }

    /// Supplies the current transcription language, Dictionary terms, and
    /// selected microphone. AppState wires this at launch.
    var speechConfiguration: () -> (language: String, vocabulary: String, microphoneUID: String?) = {
        ("auto", "", nil)
    }

    // MARK: Internals

    private let store = MeetingStore.shared
    private let summarizer = MeetingSummarizer.shared
    private let monitor = MeetingActivityMonitor()
    private var microphone: MeetingMicrophoneCapture?
    private var systemAudio: SystemAudioTap?
    private var tracks: [MeetingTranscriptionTrack] = []
    private var foldTask: Task<Void, Never>?
    private var heartbeat: Timer?
    private var activeCallApp: MeetingApp?
    private var startedAutomatically = false
    private var captions: [MeetingSpeaker: String] = [:]

    private init() {
        monitor.onCallStarted = { [weak self] app in
            Task { @MainActor in self?.callStarted(app) }
        }
        monitor.onCallEnded = { [weak self] app in
            Task { @MainActor in self?.callEnded(app) }
        }
    }

    /// Call once at launch.
    func activate() {
        recoverInterruptedMeetings()
        guard isEnabled else { return }
        if autoDetect { monitor.start() }
        primePermissionsOnce()
    }

    /// Ask for system-audio and calendar access up front, once, instead of
    /// mid-call. macOS has no public request API for "System Audio Recording":
    /// its prompt appears the first time a tap starts, so run a throwaway one.
    private func primePermissionsOnce() {
        let primedKey = "meetings_permissions_primed"
        guard !UserDefaults.standard.bool(forKey: primedKey) else { return }
        UserDefaults.standard.set(true, forKey: primedKey)
        let probe = SystemAudioTap(configuration: {
            var config = SystemAudioTap.Configuration()
            config.aggregateUID += ".permission-probe"
            return config
        }())
        if (try? probe.start()) != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { probe.stop() }
        }
        if MeetingCalendar.needsPermission {
            Task { _ = await MeetingCalendar.requestAccess() }
        }
    }

    // MARK: Detection

    private func callStarted(_ app: MeetingApp) {
        guard isEnabled, phase == .idle, !disabledAppIDs.contains(app.id) else { return }
        let event = useCalendar ? MeetingCalendar.currentEvent() : nil
        let browserWithMeeting = app.isBrowser && (event?.hasMeetingLink ?? false)
        if autoStart, !app.isBrowser || browserWithMeeting {
            start(app: app, automatic: true)
        } else {
            prompt = app
        }
    }

    private func callEnded(_ app: MeetingApp) {
        if prompt == app { prompt = nil }
        guard phase == .recording, activeCallApp == app else { return }
        stop()
    }

    func acceptPrompt() {
        guard let app = prompt else { return }
        prompt = nil
        start(app: app, automatic: false)
    }

    func dismissPrompt() {
        if let app = prompt { monitor.snooze(app) }
        prompt = nil
    }

    func dismissFinished() {
        justFinished = nil
    }

    // MARK: Recording

    /// Starts taking notes. `app` is nil for a manual start.
    func start(app: MeetingApp?, automatic: Bool) {
        guard isEnabled, phase == .idle else { return }
        let startedAt = Date()
        let event = useCalendar ? MeetingCalendar.currentEvent() : nil
        var record = MeetingRecord(title: Self.genericTitle(app: app, at: startedAt), startedAt: startedAt)
        if let event {
            record.title = event.title
            record.titleSource = .calendar
            record.calendarEventTitle = event.title
            record.attendees = event.attendees
        }
        record.sourceApp = app?.displayName
        record.sourceBundleID = app?.bundleIDs.first
        record.template = defaultTemplate ?? MeetingTemplate.suggested(forTitle: event?.title ?? "")
        record.seriesKey = MeetingOrganizer.seriesKey(title: event?.title ?? "", calendarSeriesID: event?.seriesID)
        record.status = .live

        let config = speechConfiguration()
        // Attendees' names bias recognition toward them ("Priya", not "Pre").
        let names = record.attendees.flatMap { $0.split(separator: " ").map(String.init) }.filter { !$0.contains("@") }
        let vocabulary = ([config.vocabulary] + names).filter { !$0.isEmpty }.joined(separator: "\n")
        let me = MeetingTranscriptionTrack(speaker: .me, localePreference: config.language, vocabulary: vocabulary, meetingStart: startedAt)
        let them = MeetingTranscriptionTrack(speaker: .them, localePreference: config.language, vocabulary: vocabulary, meetingStart: startedAt)
        for track in [me, them] {
            track.onSegment = { [weak self] segment in
                Task { @MainActor in self?.ingest(segment) }
            }
            track.onVolatileText = { [weak self, speaker = track.speaker] text in
                Task { @MainActor in self?.updateCaption(speaker, text) }
            }
            track.start()
        }
        tracks = [me, them]

        let meter = AudioLevelMeter { [weak self] level in
            Task { @MainActor in self?.audioLevel = level }
        }
        let microphone = MeetingMicrophoneCapture()
        microphone.onBuffer = { buffer in
            me.append(buffer)
            meter.add(buffer)
        }
        let systemAudio = SystemAudioTap()
        systemAudio.onBuffer = { buffer in  // already a private copy
            them.append(buffer)
            meter.add(buffer)
        }
        do {
            try microphone.start(deviceUID: config.microphoneUID)
        } catch {
            os_log(.error, log: meetingRecorderLog, "meeting mic failed: %{public}@", error.localizedDescription)
            lastError = "Couldn't open the microphone: \(error.localizedDescription)"
        }
        do {
            try systemAudio.start()
        } catch {
            // Without system audio only the user's side is captured; keep
            // going rather than losing the meeting.
            os_log(.error, log: meetingRecorderLog, "system audio tap failed: %{public}@", error.localizedDescription)
            lastError = "Couldn't capture call audio (\(error.localizedDescription)). Only your microphone is being transcribed."
        }
        self.microphone = microphone
        self.systemAudio = systemAudio

        activeCallApp = app
        startedAutomatically = automatic
        lastTime = MeetingRetrieval.previousInSeries(of: record.seriesKey, before: startedAt, in: store.meetings)
        catchUp = ""
        notepad = ""
        captions = [:]
        liveCaption = ""
        current = record
        phase = .recording
        store.save(record)

        // Crash safety and rolling notes: persist and try a fold every 30s.
        heartbeat = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let current = self.current, self.phase == .recording else { return }
                self.store.save(current)
                self.scheduleFold(force: false)
            }
        }
        os_log(.info, log: meetingRecorderLog, "meeting started (%{public}@, automatic: %d)", app?.displayName ?? "manual", automatic ? 1 : 0)
    }

    /// Ends the meeting and writes the final notes.
    func stop() {
        guard phase == .recording, var record = current else { return }
        phase = .finishing
        heartbeat?.invalidate()
        heartbeat = nil
        microphone?.stop()
        systemAudio?.stop()
        microphone = nil
        systemAudio = nil
        audioLevel = 0
        record.endedAt = Date()
        record.status = .processing
        current = record
        store.save(record)
        liveCaption = ""

        let tracks = self.tracks
        self.tracks = []
        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                for track in tracks { group.addTask { await track.finish() } }
            }
            await self.finalize(discardIfEmpty: self.startedAutomatically)
        }
    }

    /// Throws the current meeting away without saving notes.
    func discard() {
        guard let record = current else { return }
        heartbeat?.invalidate()
        microphone?.stop()
        systemAudio?.stop()
        tracks.forEach { $0.cancel() }
        tracks = []
        foldTask?.cancel()
        store.delete(record)
        current = nil
        phase = .idle
    }

    /// The user typed a title: it is theirs and never replaced by the AI.
    func rename(to title: String) {
        guard current != nil else { return }
        current?.title = title
        current?.titleSource = .user
    }

    // MARK: Transcript and rolling notes

    private func ingest(_ segment: MeetingSegment) {
        guard current != nil else { return }
        current?.segments.append(segment)
        // While finishing, the final flush owns the rolling notes.
        if phase == .recording { scheduleFold(force: false) }
    }

    private func updateCaption(_ speaker: MeetingSpeaker, _ text: String) {
        captions[speaker] = text
        liveCaption = [captions[.them].map { $0.isEmpty ? nil : "Them: \($0)" } ?? nil,
                       captions[.me].map { $0.isEmpty ? nil : "You: \($0)" } ?? nil]
            .compactMap { $0 }
            .joined(separator: "\n")
    }

    /// Folds ready transcript into the rolling notes, one chunk at a time.
    /// Segments from the last few seconds are held back while live because
    /// the two tracks finalize at slightly different times.
    private func scheduleFold(force: Bool) {
        guard foldTask == nil, current != nil else { return }
        foldTask = Task { @MainActor in
            defer { foldTask = nil }
            await foldAvailableChunks(force: force)
        }
    }

    private func foldAvailableChunks(force: Bool) async {
        guard await summarizer.isAvailable else { return }
        while let record = current, !Task.isCancelled {
            let elapsed = (record.endedAt ?? Date()).timeIntervalSince(record.startedAt)
            let pending = MeetingTranscript.removingEchoes(record.segments)
                .filter { $0.start >= record.rollingState.coveredUntil && (force || $0.end < elapsed - 10) }
                .sorted { $0.start < $1.start }
            let budget = await summarizer.chunkBudget(for: record.rollingState)
            guard let chunk = MeetingChunker.nextChunk(pending: pending, budgetTokens: budget, force: force) else { return }
            let context = MeetingContextInfo(title: record.title, attendees: record.attendees, app: record.sourceApp)
            do {
                let next = try await summarizer.fold(chunk, into: record.rollingState, context: context)
                current?.rollingState = next
                if let current { store.save(current) }
            } catch {
                os_log(.error, log: meetingRecorderLog, "rolling notes failed: %{public}@", error.localizedDescription)
                // Skip past this chunk so one bad stretch can't stall the notes.
                current?.rollingState.coveredUntil = chunk.endTime
                if !force { return }
            }
        }
    }

    private func finalize(discardIfEmpty: Bool) async {
        // The tracks' last segments hop to the main actor asynchronously;
        // give them a moment to land before summarizing.
        try? await Task.sleep(for: .milliseconds(300))
        // Let any in-flight live fold finish, then flush the tail.
        if let running = foldTask { await running.value }
        await foldAvailableChunks(force: true)
        guard var record = current else { return }
        record.userNotes = notepad

        let spokenWords = record.segments.reduce(0) { $0 + $1.text.split(separator: " ").count }
        if discardIfEmpty, spokenWords < 5, record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // An automatic capture that caught nothing (a mic check, a call
            // that never connected) isn't worth a note.
            store.delete(record)
            current = nil
            phase = .idle
            return
        }

        current = record
        record = await streamFinalNotes(into: record)
        store.save(record)
        current = nil
        phase = .idle
        lastTime = nil
        catchUp = ""
        justFinished = record
        os_log(.info, log: meetingRecorderLog, "meeting saved: %{public}@ (%{public}@)", record.title, record.status.rawValue)
    }

    /// Streams the final notes into `current` so the meeting page fills in
    /// live, then returns the finished record.
    private func streamFinalNotes(into record: MeetingRecord) async -> MeetingRecord {
        var record = record
        guard await summarizer.isAvailable, !(record.rollingState.isEmpty && record.userNotes.isEmpty) else {
            record.status = .transcriptOnly
            return record
        }
        let context = MeetingContextInfo(
            title: record.title, attendees: record.attendees, app: record.sourceApp,
            template: record.template, duration: record.duration
        )
        isWritingNotes = true
        defer { isWritingNotes = false }
        do {
            var latest: MeetingNotes?
            for try await partial in try await summarizer.streamFinalNotes(state: record.rollingState, userNotes: record.userNotes, context: context) {
                latest = partial
                current?.notes = partial
            }
            guard let notes = latest else { throw MeetingSummarizer.Failure.timedOut }
            record.notes = notes
            if record.titleSource.isReplaceable, !notes.title.isEmpty, notes.title != context.title {
                record.title = notes.title
                record.titleSource = .ai
            }
            record.status = .ready
        } catch {
            os_log(.error, log: meetingRecorderLog, "final notes failed: %{public}@", error.localizedDescription)
            record.notes = nil
            record.status = .transcriptOnly
        }
        return record
    }

    /// "Catch me up": streams a few bullets about what's happening now.
    func catchMeUp() {
        guard let record = current, phase == .recording, !isCatchingUp else { return }
        isCatchingUp = true
        catchUp = ""
        let recent = MeetingTranscript.render(
            MeetingTranscript.removingEchoes(record.segments)
                .filter { $0.end >= record.rollingState.coveredUntil - 30 }
        )
        let context = MeetingContextInfo(title: record.title, attendees: record.attendees, app: record.sourceApp)
        Task { @MainActor in
            defer { isCatchingUp = false }
            do {
                for try await text in try await summarizer.streamCatchUp(state: record.rollingState, recentTranscript: recent, context: context) {
                    catchUp = text
                }
            } catch {
                catchUp = "Couldn't catch you up: \(error.localizedDescription)"
            }
        }
    }

    func dismissCatchUp() {
        catchUp = ""
    }

    /// Writes final notes (and an AI title when the current one is generic).
    static func withFinalNotes(_ record: MeetingRecord, summarizer: MeetingSummarizer) async -> MeetingRecord {
        var record = record
        guard await summarizer.isAvailable, !(record.rollingState.isEmpty && record.userNotes.isEmpty) else {
            record.status = .transcriptOnly
            return record
        }
        let context = MeetingContextInfo(
            title: record.title,
            attendees: record.attendees,
            app: record.sourceApp,
            template: record.template,
            duration: record.duration
        )
        do {
            let notes = try await summarizer.finalNotes(state: record.rollingState, userNotes: record.userNotes, context: context)
            record.notes = notes
            if record.titleSource.isReplaceable, !notes.title.isEmpty {
                record.title = notes.title
                record.titleSource = .ai
            }
            record.status = .ready
        } catch {
            os_log(.error, log: meetingRecorderLog, "final notes failed: %{public}@", error.localizedDescription)
            record.status = .transcriptOnly
        }
        return record
    }

    /// Rebuilds the notes for a saved meeting from its transcript.
    func regenerateNotes(for record: MeetingRecord) async {
        var record = record
        record.rollingState = MeetingRollingState()
        record.status = .processing
        store.save(record)
        let segments = MeetingTranscript.removingEchoes(record.segments).sorted { $0.start < $1.start }
        let context = MeetingContextInfo(title: record.title, attendees: record.attendees, app: record.sourceApp)
        var cursor = 0
        while cursor < segments.count, await summarizer.isAvailable {
            let budget = await summarizer.chunkBudget(for: record.rollingState)
            guard let chunk = MeetingChunker.nextChunk(pending: Array(segments[cursor...]), budgetTokens: budget, force: true),
                  !chunk.segments.isEmpty else { break }
            if let next = try? await summarizer.fold(chunk, into: record.rollingState, context: context) {
                record.rollingState = next
            }
            cursor += chunk.segments.count
        }
        record = await Self.withFinalNotes(record, summarizer: summarizer)
        store.save(record)
    }

    /// Meetings interrupted by a quit or crash still have their transcript on
    /// disk; finish their notes in the background.
    private func recoverInterruptedMeetings() {
        let interrupted = store.meetings.filter { $0.status == .live || $0.status == .processing }
        for var record in interrupted {
            if record.endedAt == nil {
                record.endedAt = record.segments.map(\.end).max().map { record.startedAt.addingTimeInterval($0) } ?? record.startedAt
            }
            store.save(record)
            Task { await regenerateNotes(for: record) }
        }
    }

    /// Toggles the live captions from the notepad.
    func toggleCaptions() {
        liveCaptions.toggle()
    }

    private static func genericTitle(app: MeetingApp?, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        return "\(app?.displayName ?? "Meeting") call at \(formatter.string(from: date))"
    }
}


/// Peak loudness of both meeting tracks, published about ten times a second
/// with a quick attack and slow release so the level bars read as speech.
final class AudioLevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var level: Float = 0
    private var lastPublish = Date.distantPast
    private let publish: (Float) -> Void

    init(publish: @escaping (Float) -> Void) {
        self.publish = publish
    }

    func add(_ buffer: AVAudioPCMBuffer) {
        guard let rms = Self.rms(buffer) else { return }
        // Map roughly -55…-10 dBFS onto 0…1.
        let db = 20 * log10(max(rms, 0.000_01))
        let normalized = max(0, min(1, (db + 55) / 45))
        lock.lock()
        level = normalized > level ? normalized : level * 0.85 + normalized * 0.15
        let now = Date()
        let due = now.timeIntervalSince(lastPublish) >= 0.1
        if due { lastPublish = now }
        let value = level
        lock.unlock()
        if due { publish(value) }
    }

    private static func rms(_ buffer: AVAudioPCMBuffer) -> Float? {
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard buffer.format.commonFormat == .pcmFormatFloat32, let first = list.first, let data = first.mData else { return nil }
        let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        guard count > 0 else { return nil }
        let samples = data.assumingMemoryBound(to: Float.self)
        var sum: Float = 0
        // Every 4th sample is plenty for a level meter.
        var index = 0
        while index < count {
            sum += samples[index] * samples[index]
            index += 4
        }
        return (sum / Float((count + 3) / 4)).squareRoot()
    }
}
