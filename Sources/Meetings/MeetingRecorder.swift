import AppKit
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
    /// Fast-changing call signals (level bars, captions) live on their own
    /// object so only the views that draw them re-render ~10 times a second.
    let live = MeetingLiveSignals()
    /// A detected call waiting for the user to say "take notes".
    @Published private(set) var prompt: MeetingApp?
    /// A meeting whose notes just finished, for the "notes ready" toast.
    @Published private(set) var justFinished: MeetingRecord?
    /// A capture problem in the current meeting (e.g. no system audio),
    /// shown in the notepad.
    @Published private(set) var lastError: String?
    /// The previous meeting in this series, shown as a "last time" brief.
    @Published private(set) var lastTime: MeetingRecord?
    /// Streaming "catch me up" text for the current meeting.
    @Published private(set) var catchUp: String = ""
    @Published private(set) var isCatchingUp = false
    /// True while the final notes are streaming in.
    @Published private(set) var isWritingNotes = false

    // MARK: Settings

    static let autoDetectKey = "meetings_auto_detect"
    static let autoStartKey = "meetings_auto_start"
    static let showNotepadKey = "meetings_show_notepad"

    private static func flag(_ key: String, default defaultValue: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? defaultValue
    }

    private func setFlag(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
        objectWillChange.send()
    }

    static let enabledKey = "meetings_enabled"

    /// The master switch for meeting notes. Off means no call detection, no
    /// prompts, no notepad, and no dashboard tile; saved meetings stay
    /// browsable. Off by default: meeting notes are still being refined, so
    /// people opt in from Settings → Meetings rather than having it (and its
    /// permission prompts) on out of the box.
    var isEnabled: Bool {
        get { Self.flag(Self.enabledKey, default: false) }
        set {
            setFlag(Self.enabledKey, newValue)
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
        get { Self.flag(Self.autoDetectKey, default: true) }
        set {
            setFlag(Self.autoDetectKey, newValue)
            newValue && isEnabled ? monitor.start() : monitor.stop()
        }
    }

    /// Record detected calls without asking.
    var autoStart: Bool {
        get { Self.flag(Self.autoStartKey, default: true) }
        set { setFlag(Self.autoStartKey, newValue) }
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

    /// What floats over the screen during a meeting.
    enum OverlayMode: String, CaseIterable {
        case pill
        case notepad
        case off

        var title: String {
            switch self {
            case .pill: return "Recording pill"
            case .notepad: return "Open notepad"
            case .off: return "None — work in the background"
            }
        }
    }

    static let overlayModeKey = "meetings_overlay_mode"

    var overlayMode: OverlayMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: Self.overlayModeKey), let mode = OverlayMode(rawValue: raw) {
                return mode
            }
            // Earlier builds stored a show-notepad switch.
            return Self.flag(Self.showNotepadKey, default: true) ? .pill : .off
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.overlayModeKey)
            objectWillChange.send()
        }
    }

    var liveCaptions: Bool {
        get { Self.flag(Self.liveCaptionsKey, default: false) }
        set { setFlag(Self.liveCaptionsKey, newValue) }
    }

    /// Title meetings and list attendees from the calendar.
    var useCalendar: Bool {
        get { Self.flag(Self.useCalendarKey, default: true) }
        set { setFlag(Self.useCalendarKey, newValue) }
    }

    /// nil means "pick from the meeting title".
    var defaultTemplate: MeetingTemplate? {
        get { UserDefaults.standard.string(forKey: Self.defaultTemplateKey).flatMap(MeetingTemplate.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: Self.defaultTemplateKey); objectWillChange.send() }
    }

    /// Supplies the current transcription language, Dictionary terms, exact
    /// corrections ("heard -> wanted" lines), and selected microphone.
    /// AppDelegate wires this at launch.
    var speechConfiguration: () -> (language: String, vocabulary: String, corrections: String, microphoneUID: String?) = {
        ("auto", "", "", nil)
    }

    /// Saves a word fix to the Dictionary (an exact correction plus a
    /// vocabulary term), so dictation and future meetings get it right.
    /// AppDelegate wires this at launch.
    var learnCorrection: ((_ heard: String, _ correct: String) -> Void)?

    /// Exact corrections applied to every transcript line of the current
    /// meeting as it arrives.
    private var corrections: [TranscriptTidier.CorrectionMapping] = []
    /// Distinct technical markers heard so far, and whether enough have appeared
    /// to treat the call as technical (so "cash" becomes "cache" only then).
    private var technicalMarkers = Set<String>()
    private var contextIsTechnical = false

    // MARK: Internals

    private let store = MeetingStore.shared
    private let summarizer = MeetingSummarizer.shared
    private let monitor = MeetingActivityMonitor()
    private var microphone: MeetingMicrophoneCapture?
    private var systemAudio: SystemAudioTap?
    private var micAudioWriter: MeetingTrackAudioWriter?
    private var systemAudioWriter: MeetingTrackAudioWriter?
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
        let event = useCalendar && app.isBrowser ? MeetingCalendar.currentEvent() : nil
        switch MeetingAutoStartDecision.decide(
            notesEnabled: isEnabled,
            idle: phase == .idle,
            appExcluded: disabledAppIDs.contains(app.id),
            autoStart: autoStart,
            isBrowser: app.isBrowser,
            calendarHasMeetingLink: event?.hasMeetingLink ?? false
        ) {
        case .record: start(app: app, automatic: true)
        case .ask: prompt = app
        case .ignore: break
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
        // Name the meeting from what's actually happening: the calendar event
        // that is ongoing now (if any), checked against the call app's on-screen
        // window title. Attendees come only from a matched event, never guessed,
        // so a call that isn't the nearby event never inherits the wrong people.
        let event = useCalendar ? MeetingCalendar.currentEvent(app: app) : nil
        let match = event.map { CalendarMatch(title: $0.title, attendees: $0.attendees, seriesID: $0.seriesID) }
        // Slack's window title is the workspace name ("Razorpay Software
        // Limited"), never the huddle — skip it so the generic "Slack huddle"
        // title stands until the AI retitles from the transcript.
        let windowTitle = app.flatMap { $0.id == "slack" ? nil : MeetingWindowTitle.current(for: $0) }
        let identity = MeetingTitleResolver.resolve(
            event: match, windowTitle: windowTitle,
            fallback: Self.genericTitle(app: app, at: startedAt)
        )
        var record = MeetingRecord(title: identity.title, startedAt: startedAt)
        record.titleSource = identity.titleSource
        record.calendarEventTitle = identity.calendarEventTitle
        record.attendees = identity.attendees
        record.sourceApp = app?.displayName
        record.sourceBundleID = app?.bundleIDs.first
        record.template = defaultTemplate ?? MeetingTemplate.suggested(forTitle: identity.title)
        record.seriesKey = MeetingOrganizer.seriesKey(title: identity.title, calendarSeriesID: identity.seriesID)
        record.status = .live

        lastError = nil
        technicalMarkers = []
        contextIsTechnical = false
        let config = speechConfiguration()
        corrections = TranscriptTidier.CorrectionMapping.parse(config.corrections)
        // Attendees' names bias recognition toward them ("Priya", not "Pre"); a
        // technical glossary biases it toward "cache"/"Freshdesk"/"MCP" too.
        let names = record.attendees.flatMap { $0.split(separator: " ").map(String.init) }.filter { !$0.contains("@") }
        // Names and the user's own terms rank first so they survive the term
        // cap; the general technical glossary is lowest priority.
        let vocabulary = (names + [config.vocabulary, MeetingVocabulary.technical]).filter { !$0.isEmpty }.joined(separator: "\n")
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
            Task { @MainActor in self?.live.audioLevel = level }
        }
        // Record each track to a temporary 16 kHz file for post-call speaker
        // detection, but only when the models are installed — otherwise no
        // audio is ever written to disk.
        if MeetingDiarizerModel.isInstalled {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("megaphone-diar", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            micAudioWriter = MeetingTrackAudioWriter(url: dir.appendingPathComponent("\(record.id)-mic.caf"))
            systemAudioWriter = MeetingTrackAudioWriter(url: dir.appendingPathComponent("\(record.id)-system.caf"))
        }
        let micWriter = micAudioWriter
        let systemWriter = systemAudioWriter
        let microphone = MeetingMicrophoneCapture()
        microphone.onBuffer = { buffer in
            me.append(buffer)
            meter.add(buffer)
            micWriter?.append(buffer)
        }
        let systemAudio = SystemAudioTap()
        systemAudio.onBuffer = { buffer in  // already a private copy
            them.append(buffer)
            meter.add(buffer)
            systemWriter?.append(buffer)
        }
        // Self-healing across device switches; never throws, so a mic hiccup
        // can't abort the meeting.
        microphone.start(deviceUID: config.microphoneUID)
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
        live.caption = ""
        current = record
        phase = .recording
        store.save(record)
        readScreenRosterIfNeeded(app: app)

        // Crash safety and rolling notes: persist and try a fold every 30s.
        heartbeat = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let current = self.current, self.phase == .recording else { return }
                self.store.save(current)
                self.scheduleFold()
            }
        }
        os_log(.info, log: meetingRecorderLog, "meeting started (%{public}@, automatic: %d)", app?.displayName ?? "manual", automatic ? 1 : 0)
    }

    /// Best-effort: when the calendar gave no attendees, name the people on the
    /// call from the app's on-screen roster via Accessibility. Runs off the main
    /// actor (the AX walk can block a couple of seconds) after a short delay so
    /// the call UI has drawn its roster, and only takes effect while the meeting
    /// is still recording and still has no attendees. A no-op without
    /// Accessibility permission, so it never blocks or prompts mid-call.
    private func readScreenRosterIfNeeded(app: MeetingApp?) {
        // Slack is excluded: its window exposes the channel's member list (often
        // a dozen-plus people), not the handful actually in the huddle, so an AX
        // read there attaches the wrong attendees. Better none than wrong.
        guard let app, app.id != "slack", current?.attendees.isEmpty == true else { return }
        let bundleIDs = app.bundleIDs
        Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let roster = MeetingAXRoster.read(bundleIDs: bundleIDs), roster.count >= 2 else { return }
            await self?.applyScreenRoster(roster)
        }
    }

    private func applyScreenRoster(_ names: [String]) {
        guard phase == .recording, var record = current, record.attendees.isEmpty else { return }
        record.attendees = names
        current = record
        store.save(record)
        os_log(.info, log: meetingRecorderLog, "named %d participants from the call window", names.count)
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
        live.audioLevel = 0
        record.endedAt = Date()
        record.status = .processing
        current = record
        store.save(record)
        live.caption = ""

        let tracks = self.tracks
        self.tracks = []
        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                for track in tracks { group.addTask { await track.finish() } }
            }
            await self.finalize()
        }
    }

    /// Fixes a misheard word in a meeting (live or saved) and, when
    /// `remember` is set, teaches the Dictionary so it's right next time.
    func correct(_ heard: String, to correct: String, in meeting: MeetingRecord, remember: Bool) {
        if let live = current, live.id == meeting.id {
            current = MeetingCorrection.apply(heard: heard, correct: correct, to: live)
            corrections.append(TranscriptTidier.CorrectionMapping(spoken: heard, replacement: correct))
            if let current { store.save(current) }
        } else {
            store.save(MeetingCorrection.apply(heard: heard, correct: correct, to: meeting))
        }
        if remember { learnCorrection?(heard, correct) }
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
        var segment = segment
        if !corrections.isEmpty {
            segment.text = TranscriptTidier.apply(corrections: corrections, to: segment.text)
        }
        // Once the call is clearly technical, fix domain homophones live
        // ("cash" -> "cache"); earlier lines are swept at finalization.
        technicalMarkers.formUnion(MeetingTermCorrection.markerHits(in: segment.text))
        if !contextIsTechnical, MeetingTermCorrection.isTechnical(hits: technicalMarkers) { contextIsTechnical = true }
        if contextIsTechnical { segment.text = MeetingTermCorrection.correct(segment.text) }
        // Drop fillers, stutters, and ASR artifacts; a line that was only
        // filler ("Um.") becomes empty and isn't worth keeping.
        segment.text = MeetingTranscriptCleanup.clean(segment.text)
        guard !segment.text.isEmpty else { return }
        current?.segments.append(segment)
        // While finishing, the final flush owns the rolling notes.
        if phase == .recording { scheduleFold() }
    }

    private func updateCaption(_ speaker: MeetingSpeaker, _ text: String) {
        captions[speaker] = text
        live.caption = [(MeetingSpeaker.them, captions[.them]), (.me, captions[.me])]
            .compactMap { [remote = current?.remoteSpeakerName] speaker, text in
                text.flatMap { $0.isEmpty ? nil : "\(speaker == .me ? "You" : (remote ?? "Them")): \($0)" }
            }
            .joined(separator: "\n")
    }

    private func scheduleFold() {
        guard foldTask == nil, current != nil else { return }
        foldTask = Task { @MainActor in
            defer { foldTask = nil }
            await foldAvailableChunks(force: false)
        }
    }

    /// Folds ready transcript into the rolling notes, one chunk at a time.
    /// While live, segments from the last few seconds are held back because
    /// the two tracks finalize at slightly different times.
    private func foldAvailableChunks(force: Bool) async {
        guard await summarizer.isAvailable else { return }
        while let record = current, !Task.isCancelled {
            let elapsed = (record.endedAt ?? Date()).timeIntervalSince(record.startedAt)
            // Echo removal only compares lines within its 3 s window, so the
            // already-folded past can be skipped without changing the result.
            let recent = record.segments.filter { $0.end >= record.rollingState.coveredUntil - 3 }
            let pending = MeetingTranscript.removingEchoes(recent)
                .filter { $0.start >= record.rollingState.coveredUntil && (force || $0.end < elapsed - 10) }
                .sorted { $0.start < $1.start }
            guard !pending.isEmpty else { return }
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

    private func finalize() async {
        // The tracks' last segments hop to the main actor asynchronously;
        // give them a moment to land before summarizing.
        try? await Task.sleep(for: .milliseconds(300))
        // Let any in-flight live fold finish, then flush the tail.
        if let running = foldTask { await running.value }
        await foldAvailableChunks(force: true)
        guard var record = current else { return }
        record.userNotes = notepad

        let spokenWords = record.segments.reduce(0) { $0 + $1.text.split(separator: " ").count }
        if startedAutomatically, spokenWords < 5, record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // An automatic capture that caught nothing (a mic check, a call
            // that never connected) isn't worth a note.
            discardAudioWriters()
            store.delete(record)
            current = nil
            phase = .idle
            return
        }

        // A final homophone sweep, so lines captured before the call was
        // recognised as technical get the same corrections (idempotent).
        if contextIsTechnical {
            record.segments = record.segments.map {
                var segment = $0
                segment.text = MeetingTermCorrection.correct(segment.text)
                return segment
            }
        }

        // Fuzzy/phonetic correction of misheard names and terms against THIS
        // meeting's own vocabulary — no hand-written rules, and safe because a
        // word is only rewritten to something that belongs to this meeting.
        applyPhoneticCorrection(to: &record)

        // Acoustic speaker detection on the recorded tracks (if installed),
        // before notes so the summarizer sees the labelled transcript.
        await applyDiarization(to: &record)

        current = record
        isWritingNotes = true
        record = await Self.withFinalNotes(record, summarizer: summarizer) { [weak self] partial in
            // The meeting page fills in as the notes stream.
            self?.current?.notes = partial
        }
        isWritingNotes = false
        store.save(record)
        current = nil
        phase = .idle
        lastTime = nil
        catchUp = ""
        justFinished = record
        os_log(.info, log: meetingRecorderLog, "meeting saved: %{public}@ (%{public}@)", record.title, record.status.rawValue)
    }

    /// Corrects misheard names and terms across the transcript by matching them
    /// to this meeting's own vocabulary (attendees, title, learned corrections,
    /// and the distinctive terms actually spoken), using macOS's dictionary to
    /// leave ordinary words alone. This is the general form of the homophone
    /// fix — no per-word rules — and stays safe because the target must belong
    /// to this meeting (a finance call has no "cache" to map "cash" onto).
    private func applyPhoneticCorrection(to record: inout MeetingRecord) {
        let checker = NSSpellChecker.shared
        var ordinaryCache: [String: Bool] = [:]
        let isOrdinary: (String) -> Bool = { word in
            if let cached = ordinaryCache[word] { return cached }
            let known = checker.checkSpelling(of: word, startingAt: 0, language: nil,
                                              wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
            ordinaryCache[word] = known
            return known
        }
        let fullText = record.segments.map(\.text).joined(separator: " ")
        var vocab = Set<String>()
        vocab.formUnion(record.attendees.map(MeetingPerson.shortName))
        vocab.formUnion(record.title.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 })
        vocab.formUnion(corrections.map(\.replacement))
        vocab.formUnion(MeetingTerms.distinctive(in: fullText, isOrdinary: isOrdinary))
        let vocabulary = vocab.filter { $0.count >= 2 }
        guard !vocabulary.isEmpty else { return }
        record.segments = record.segments.map {
            var segment = $0
            segment.text = MeetingPhoneticCorrector.correct(segment.text, vocabulary: Array(vocabulary), isOrdinary: isOrdinary)
            return segment
        }
    }

    /// Closes and deletes the recorded track files without diarizing (the
    /// meeting is being thrown away).
    private func discardAudioWriters() {
        for url in [micAudioWriter?.finish(), systemAudioWriter?.finish()].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
        micAudioWriter = nil
        systemAudioWriter = nil
    }

    /// Runs acoustic diarization on the recorded track files and labels the
    /// transcript with per-speaker identities, then deletes the audio. A no-op
    /// unless speaker detection is installed and both tracks were recorded.
    /// The heavy model work runs off the main actor; only the gate decision and
    /// label application touch the record.
    private func applyDiarization(to record: inout MeetingRecord) async {
        let micURL = micAudioWriter?.finish()
        let systemURL = systemAudioWriter?.finish()
        micAudioWriter = nil
        systemAudioWriter = nil
        defer { for url in [micURL, systemURL].compactMap({ $0 }) { try? FileManager.default.removeItem(at: url) } }
        guard MeetingDiarizerModel.isInstalled, micURL != nil || systemURL != nil else { return }

        let segments = record.segments
        // The people on the call, as short names, to put real names on the
        // remote speakers instead of "Speaker 1".
        let roster = record.attendees.map(MeetingPerson.shortName).filter { !$0.isEmpty }
        let labelled: [MeetingSegment]? = await Task.detached(priority: .userInitiated) {
            guard let engine = MeetingDiarizerEngine() else { return nil }
            func diarize(_ url: URL?) -> DiarResult {
                guard let url, let samples = MeetingTrackAudioWriter.samples(at: url), !samples.isEmpty else { return .empty }
                return engine.diarize(samples: samples, sampleRate: 16_000)
            }
            // Only split a track that genuinely had more than one voice — a solo
            // mic or a 1:1 must never be carved into fake speakers.
            let mic = diarize(micURL)
            let system = diarize(systemURL)
            let micGated = MeetingDiarizer.isMultiSpeaker(mic.speakingTimes) ? mic : .empty
            let systemGated = MeetingDiarizer.isMultiSpeaker(system.speakingTimes) ? system : .empty
            guard !micGated.isEmpty || !systemGated.isEmpty else { return nil }

            let dominantMic = micGated.speakingTimes.max { $0.value < $1.value }.map { "M_" + $0.key }
            var names: [String: String] = [:]
            // Mic track: the dominant voice is "You", other in-room voices are
            // "In-room N" (no roster can name people in the room).
            for key in Set(micGated.segments.map(\.speaker)) {
                names["M_" + key] = MeetingDiarizer.displayName(for: "M_" + key, dominantMicKey: dominantMic)
            }
            // Remote track: try to put real names on the detected speakers by
            // matching the roster against who talked most; fall back to
            // "Speaker N" for any left unmatched.
            let remoteKeys = Set(systemGated.segments.map { "R_" + $0.speaker })
            let remoteTimes = Dictionary(uniqueKeysWithValues: systemGated.speakingTimes.map { ("R_" + $0.key, $0.value) })
            let matched = MeetingDiarizer.preMatchRoster(
                mapping: Dictionary(uniqueKeysWithValues: remoteKeys.map { ($0, $0) }),
                speakingTimes: remoteTimes, roster: roster
            )
            for key in remoteKeys {
                let name = matched[key] ?? key
                names[key] = name == key ? MeetingDiarizer.displayName(for: key, dominantMicKey: dominantMic) : name
            }
            return MeetingDiarizer.label(segments, system: systemGated, mic: micGated, names: names)
        }.value

        if let labelled {
            record.segments = labelled
            os_log(.info, log: meetingRecorderLog, "diarized %d segments", labelled.count)
        }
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

    /// Writes the final notes, and an AI title when the current one is
    /// generic. `onPartial` receives the notes as they stream. On failure the
    /// record keeps whatever notes it already had, so regenerating never
    /// loses them.
    static func withFinalNotes(
        _ record: MeetingRecord,
        summarizer: MeetingSummarizer,
        onPartial: ((MeetingNotes) -> Void)? = nil
    ) async -> MeetingRecord {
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
            var latest: MeetingNotes?
            for try await partial in try await summarizer.streamFinalNotes(state: record.rollingState, userNotes: record.userNotes, context: context) {
                latest = partial
                onPartial?(partial)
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

    private static func genericTitle(app: MeetingApp?, at date: Date) -> String {
        // Slack's window is the workspace/channel, not a meeting — don't let it
        // become the title. "Slack huddle" is a clean placeholder the AI retitles
        // from what was actually said.
        if app?.id == "slack" { return "Slack huddle" }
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


/// The live meeting's fast-changing signals, observed only by the views that
/// draw them (level bars, captions).
@MainActor
final class MeetingLiveSignals: ObservableObject {
    /// 0…1 loudness of the call (both sides).
    @Published var audioLevel: Float = 0
    /// In-progress speech ("Them: …\nYou: …"), for live captions.
    @Published var caption: String = ""
}
