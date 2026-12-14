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
///    on-device transcription tracks; every ~3 minutes of conversation is
///    summarised on its own into a stored window record (see
///    `MeetingNotesPipeline`), and everything is saved as it goes.
/// 4. When the call app lets go of the mic the meeting ends; once speaker
///    labels and corrections are applied, changed or failed windows are
///    summarised again, the records are reduced into the final notes, the
///    title is upgraded if it was generic, and the Markdown lands in the
///    notes folder.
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
    /// True while `writeMissingNotes()` works through saved meetings.
    @Published private(set) var isWritingMissingNotes = false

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
    /// What the spell checker knows, asked the same way dictation asks.
    private let spellCheck = SpellCheckLookup()
    /// Distinct technical markers heard so far, and whether enough have appeared
    /// to treat the call as technical (so "post gres" becomes "Postgres" only then).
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
    private var mapTask: Task<Void, Never>?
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
        let match = event.map {
            CalendarMatch(title: $0.title, attendees: $0.attendees, seriesID: $0.seriesID,
                          isWeakMatch: MeetingTitleResolver.isWeakMatch(eventStart: $0.start, eventEnd: $0.end, callStart: startedAt))
        }
        // Slack's window title is the workspace name ("Acme Corporation"),
        // never the huddle — skip it so the generic "Slack huddle"
        // title stands until the AI retitles from the transcript.
        // Reading the call window is the user's choice (On-Screen Context).
        let mayReadScreen = OnScreenContext.isEnabled()
        let windowTitle = app.flatMap { mayReadScreen && $0.id != "slack" ? MeetingWindowTitle.current(for: $0) : nil }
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
        let me = MeetingTranscriptionTrack(speaker: .me, localePreference: config.language, vocabulary: vocabulary)
        let them = MeetingTranscriptionTrack(speaker: .them, localePreference: config.language, vocabulary: vocabulary)
        // One host-clock origin for the whole meeting: every buffer of both
        // tracks is stamped against it, so a gap in either track's audio
        // can't shift its lines or misorder them against the other track.
        let origin = MeetingTrackClock.origin(
            hostNow: MeetingCaptureStamp.seconds(hostTime: mach_absolute_time()),
            secondsSinceMeetingStart: Date().timeIntervalSince(startedAt)
        )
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
        microphone.onBuffer = { buffer, hostTime in
            let stamp = MeetingCaptureStamp(hostTime: hostTime, arrivalHostTime: mach_absolute_time(), origin: origin)
            me.append(buffer, stamp: stamp)
            meter.add(buffer)
            micWriter?.append(buffer, stamp: stamp)
        }
        let systemAudio = SystemAudioTap()
        systemAudio.onBuffer = { buffer, hostTime in  // already a private copy
            let stamp = MeetingCaptureStamp(hostTime: hostTime, arrivalHostTime: mach_absolute_time(), origin: origin)
            them.append(buffer, stamp: stamp)
            meter.add(buffer)
            systemWriter?.append(buffer, stamp: stamp)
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

        // Crash safety and live notes: persist and check for a ready window
        // every 30s.
        heartbeat = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let current = self.current, self.phase == .recording else { return }
                self.store.save(current)
                self.scheduleMap()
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
        guard OnScreenContext.isEnabled(), let app, app.id != "slack", current?.attendees.isEmpty == true else { return }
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
        // An in-flight window would hold up the final pass (and read the
        // transcript before speaker labels exist); drop it, and the final
        // pass summarises that stretch with everything else that's left.
        mapTask?.cancel()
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
        // Once the call is clearly technical, fix a few technical mishearings
        // live ("post gres" -> "Postgres"); earlier lines are swept at finalization.
        technicalMarkers.formUnion(MeetingTermCorrection.markerHits(in: segment.text))
        if !contextIsTechnical, MeetingTermCorrection.isTechnical(hits: technicalMarkers) { contextIsTechnical = true }
        if contextIsTechnical { segment.text = MeetingTermCorrection.correct(segment.text) }
        // Drop fillers, stutters, and ASR artifacts; a line that was only
        // filler ("Um.") becomes empty and isn't worth keeping.
        segment.text = MeetingTranscriptCleanup.clean(segment.text)
        guard !segment.text.isEmpty else { return }
        current?.segments.append(segment)
        // While finishing, the final pass owns the window notes.
        if phase == .recording { scheduleMap() }
    }

    private func updateCaption(_ speaker: MeetingSpeaker, _ text: String) {
        captions[speaker] = text
        live.caption = [(MeetingSpeaker.them, captions[.them]), (.me, captions[.me])]
            .compactMap { [remote = current?.remoteSpeakerName] speaker, text in
                text.flatMap { $0.isEmpty ? nil : "\(speaker == .me ? "You" : (remote ?? "Them")): \($0)" }
            }
            .joined(separator: "\n")
    }

    private func scheduleMap() {
        guard mapTask == nil, current != nil else { return }
        mapTask = Task { @MainActor in
            defer { mapTask = nil }
            await mapReadyWindows()
        }
    }

    /// Summarises each full window of new transcript on its own and stores
    /// the record on the meeting. A window that fails is stored as failed
    /// (and retried when the call ends), so the cursor never skips speech.
    private func mapReadyWindows() async {
        guard await summarizer.isAvailable else { return }
        let budget = await summarizer.windowBudget()
        while let record = current, phase == .recording, !Task.isCancelled {
            let context = MeetingNotesContext(record: record)
            let elapsed = Date().timeIntervalSince(record.startedAt)
            let pending = MeetingNotesPipeline.pendingSegments(record, elapsed: elapsed)
            guard let window = MeetingWindowPlanner.nextWindow(pending: pending, budgetTokens: budget, force: false, label: context.label) else { return }
            let notes = await MeetingNotesPipeline.summarize(
                window, context: context, earlierTopics: MeetingNotesPipeline.earlierTopics(record.noteWindows), mapper: summarizer
            )
            guard !Task.isCancelled, var updated = current, updated.id == record.id else { return }
            if notes.contains(where: { $0.state == .failed }) {
                os_log(.error, log: meetingRecorderLog, "a notes window failed; it will be retried when the call ends")
            }
            updated.noteWindows.append(contentsOf: notes)
            updated.rollingState = MeetingNotesPipeline.rollingState(from: updated.noteWindows)
            current = updated
            store.save(updated)
        }
    }

    private func finalize() async {
        // The tracks' last segments hop to the main actor asynchronously;
        // give them a moment to land before summarizing.
        try? await Task.sleep(for: .milliseconds(300))
        // Let the cancelled live window unwind; the final pass maps the tail
        // once speaker labels and corrections are in.
        if let running = mapTask { await running.value }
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

        // A final sweep of those fixes, so lines captured before the call was
        // recognised as technical get the same corrections (idempotent).
        if contextIsTechnical {
            record.segments = record.segments.map {
                var segment = $0
                segment.text = MeetingTermCorrection.correct(segment.text)
                return segment
            }
        }

        // Misheard names and terms, fixed toward curated vocabulary only.
        applyTermCorrection(to: &record)

        // Acoustic speaker detection on the recorded tracks (if installed),
        // before notes so the final pass sees the labelled, corrected
        // transcript: windows whose words changed are summarised again, and
        // the rest move onto the new speaker labels.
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

    /// Corrects misheard names and terms with `TermCorrector`, the matcher
    /// dictation uses. The targets are the attendees' names, the user's own
    /// Dictionary terms, and the glossary plus any context packs active for
    /// the call app; nothing harvested from the transcript is ever a target,
    /// so a word said late in the call can't rewrite an earlier line. What
    /// counts as an ordinary word comes from one spell-check pass over the
    /// whole transcript, judged exactly as dictation judges it.
    private func applyTermCorrection(to record: inout MeetingRecord) {
        let userTerms = MeetingTermCorrector.userTerms(
            attendees: record.attendees,
            dictionaryTerms: DictionaryStore.shared.activeManualTerms
        )
        let packTerms = PackResolver.mergedTerms(
            dictionary: MeetingVocabulary.glossary,
            packs: ContextPackStore.shared.resolved(forApp: record.sourceBundleID),
            limit: 600
        )
        guard !record.segments.isEmpty, !userTerms.isEmpty || !packTerms.isEmpty else { return }
        let language = speechConfiguration().language
        let transcript = record.segments.map(\.text).joined(separator: "\n")
        var unknown = spellCheck.unknownWords(in: transcript, languagePreference: language)
        let words = Set(transcript.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        if !TermCorrector.spellCheckIsInformative(unknownWords: unknown.count, totalWords: words.count) {
            // A meeting in a language the spell checker isn't set up for:
            // nothing in it counts as misheard.
            unknown = []
        }
        let everydayTerms = spellCheck.everydayPackTerms(in: packTerms, languagePreference: language)
        record.segments = MeetingTermCorrector.correct(
            record.segments,
            userTerms: userTerms,
            packTerms: packTerms,
            isOrdinary: { !unknown.contains($0) },
            isEverydayTerm: { everydayTerms.contains($0) }
        )
    }

    /// Closes and deletes the recorded track files without diarizing (the
    /// meeting is being thrown away).
    private func discardAudioWriters() {
        for recorded in [micAudioWriter?.finish(), systemAudioWriter?.finish()].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: recorded.url)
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
        let micFile = micAudioWriter?.finish()
        let systemFile = systemAudioWriter?.finish()
        micAudioWriter = nil
        systemAudioWriter = nil
        defer { for file in [micFile, systemFile].compactMap({ $0 }) { try? FileManager.default.removeItem(at: file.url) } }
        guard MeetingDiarizerModel.isInstalled, micFile != nil || systemFile != nil else { return }

        let segments = record.segments
        // What is known about the far side without listening: the attendees
        // as short names (to name voices instead of "Speaker 1"), and whether
        // the title marks the call as a 1:1. The title is used rather than the
        // record's template, which may be a user-wide default.
        let context = MeetingSpeakerContext(
            remoteNames: record.attendees.map(MeetingPerson.shortName).filter { !$0.isEmpty },
            knownOneOnOne: MeetingTemplate.suggested(forTitle: record.title) == .oneOnOne
        )
        let labelled: [MeetingSegment]? = await Task.detached(priority: .userInitiated) {
            guard let engine = MeetingDiarizerEngine() else { return nil }
            // The diarizer works in file time; its segments are moved onto
            // meeting time through the file's clock, the same capture
            // stamps the transcript was timed by, so labels land on the
            // right lines after a gap in the audio.
            func diarize(_ recorded: (url: URL, clock: MeetingTrackClock)?) -> DiarResult {
                guard let recorded, let samples = MeetingTrackAudioWriter.samples(at: recorded.url), !samples.isEmpty else {
                    return .empty
                }
                return engine.diarize(samples: samples, sampleRate: 16_000).retimed(by: recorded.clock)
            }
            let mic = diarize(micFile)
            let system = diarize(systemFile)
            // All label rules (single-speaker gates, the 1:1 rule, naming)
            // live in the pure, unit-tested MeetingDiarizer.labelSpeakers.
            return MeetingDiarizer.labelSpeakers(segments, system: system, mic: mic, context: context)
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
    /// record keeps its window notes and whatever notes it already had, so
    /// regenerating never loses them.
    static func withFinalNotes(
        _ record: MeetingRecord,
        summarizer: MeetingSummarizer,
        onPartial: ((MeetingNotes) -> Void)? = nil
    ) async -> MeetingRecord {
        var record = record
        guard await summarizer.isAvailable else {
            record.status = .transcriptOnly
            return record
        }
        let previousTitle = record.title
        let windowBudget = await summarizer.windowBudget()
        let digestBudget = await summarizer.digestBudget()
        record = await MeetingNotesPipeline.buildNotes(
            record, mapper: summarizer, reducer: summarizer,
            windowBudget: windowBudget, digestBudget: digestBudget, onPartial: onPartial
        )
        if let issue = record.notesIssue {
            os_log(.error, log: meetingRecorderLog, "notes incomplete: %{public}@", issue)
        }
        if let notes = record.notes, record.titleSource.isReplaceable, !notes.title.isEmpty, notes.title != previousTitle {
            record.title = notes.title
            record.titleSource = .ai
        }
        return record
    }

    /// Rebuilds the notes for a saved meeting from its transcript, summarising
    /// every window afresh.
    func regenerateNotes(for record: MeetingRecord) async {
        var record = record
        record.rollingState = MeetingRollingState()
        record.noteWindows = []
        record.notesIssue = nil
        record.status = .processing
        store.save(record)
        record = await Self.withFinalNotes(record, summarizer: summarizer)
        store.save(record)
    }

    /// Writes notes for every saved meeting that has a transcript but no
    /// notes, or incomplete ones — for example calls recorded while Apple
    /// Intelligence was unavailable. One at a time, newest first.
    func writeMissingNotes() async {
        guard !isWritingMissingNotes else { return }
        isWritingMissingNotes = true
        defer { isWritingMissingNotes = false }
        for record in store.meetings.filter(\.needsNotes).sorted(by: { $0.startedAt > $1.startedAt }) {
            await regenerateNotes(for: record)
        }
    }

    /// Finishes a meeting interrupted mid-call: windows already stored are
    /// kept, and only the rest (plus any that failed) is summarised.
    private func finishInterrupted(_ record: MeetingRecord) async {
        let record = await Self.withFinalNotes(record, summarizer: summarizer)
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
            Task { await finishInterrupted(record) }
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
