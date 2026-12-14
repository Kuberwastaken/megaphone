import Foundation
import Combine
import AppKit
import AVFoundation
import ServiceManagement
import ApplicationServices
import ScreenCaptureKit
import Carbon
import os.log
private let recordingLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "Recording")

struct VoiceMacro: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var command: String
    var payload: String
}

struct PrecomputedMacro {
    let original: VoiceMacro
    let normalizedCommand: String
}

enum SmartCleanupMode: String, CaseIterable, Identifiable {
    case smart
    case basic
    case exact

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: return "Smart"
        case .basic: return "Basic"
        case .exact: return "Exact"
        }
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case meetings
    case dictionary
    case smartCleanup
    case macros
    case runLog
    case debug

    var id: String { rawValue }

    static var visibleCases: [SettingsTab] {
        allCases.filter { tab in
            tab != .debug || AppBuild.isDevBundle
        }
    }

    var title: String {
        switch self {
        case .general: return "General"
        case .meetings: return "Meetings"
        case .dictionary: return "Dictionary"
        case .smartCleanup: return "Smart Cleanup"
        case .macros: return "Voice Macros"
        case .runLog: return "Run Log"
        case .debug: return "Debug"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .meetings: return "person.2.wave.2"
        case .dictionary: return "text.book.closed"
        case .smartCleanup: return "sparkles"
        case .macros: return "music.mic"
        case .runLog: return "clock.arrow.circlepath"
        case .debug: return "wrench.and.screwdriver"
        }
    }
}

enum AppBuild {
    static var isDevBundle: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) == "Megaphone Dev"
    }
}

private struct PreservedPasteboardEntry {
    let type: NSPasteboard.PasteboardType
    let value: Value

    enum Value {
        case string(String)
        case propertyList(Any)
        case data(Data)
    }
}

private struct PreservedPasteboardItem {
    let entries: [PreservedPasteboardEntry]

    init(item: NSPasteboardItem) {
        self.entries = item.types.compactMap { type in
            if let string = item.string(forType: type) {
                return PreservedPasteboardEntry(type: type, value: .string(string))
            }
            if let propertyList = item.propertyList(forType: type) {
                return PreservedPasteboardEntry(type: type, value: .propertyList(propertyList))
            }
            if let data = item.data(forType: type) {
                return PreservedPasteboardEntry(type: type, value: .data(data))
            }
            return nil
        }
    }

    func makePasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        for entry in entries {
            switch entry.value {
            case .string(let string):
                item.setString(string, forType: entry.type)
            case .propertyList(let propertyList):
                item.setPropertyList(propertyList, forType: entry.type)
            case .data(let data):
                item.setData(data, forType: entry.type)
            }
        }
        return item
    }
}

private struct PreservedPasteboardSnapshot {
    let items: [PreservedPasteboardItem]

    init(pasteboard: NSPasteboard) {
        self.items = (pasteboard.pasteboardItems ?? []).map(PreservedPasteboardItem.init)
    }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        _ = pasteboard.writeObjects(items.map { $0.makePasteboardItem() })
    }
}

private struct PendingClipboardRestore {
    let snapshot: PreservedPasteboardSnapshot
    let expectedChangeCount: Int
    let writtenTranscript: String
}

private struct TranscriptCommandParsingResult {
    let transcript: String
    let shouldPressEnterAfterPaste: Bool
}

private enum CommandInvocation: String {
    case automatic
    case manual
}

private enum SessionIntent {
    case dictation
    case command(invocation: CommandInvocation, selectedText: String)
    /// Edit mode might apply but the selection could not be read at the
    /// hotkey; resolved from the session's context before processing.
    case selectionPending(invocation: CommandInvocation)

    var isCommandMode: Bool {
        switch self {
        case .dictation:
            return false
        case .command, .selectionPending:
            return true
        }
    }

    var persistedIntent: PipelineHistoryItemIntent {
        switch self {
        case .dictation:
            return .dictation
        case .command(let invocation, _), .selectionPending(let invocation):
            switch invocation {
            case .automatic:
                return .commandAutomatic
            case .manual:
                return .commandManual
            }
        }
    }

    var persistedSelectedText: String? {
        switch self {
        case .dictation, .selectionPending:
            return nil
        case .command(_, let selectedText):
            return selectedText
        }
    }

    var isManualCommand: Bool {
        switch self {
        case .command(invocation: .manual, _), .selectionPending(invocation: .manual):
            return true
        default:
            return false
        }
    }

    static func fromPersisted(intent: PipelineHistoryItemIntent, selectedText: String?) -> SessionIntent {
        if intent == .commandAutomatic, let selectedText {
            return .command(invocation: .automatic, selectedText: selectedText)
        }
        if intent == .commandManual, let selectedText {
            return .command(invocation: .manual, selectedText: selectedText)
        }
        return .dictation
    }
}

final class AppState: ObservableObject, @unchecked Sendable {
    private enum ActiveAudioInterruption {
        case muted(previouslyMuted: Bool)
    }

    private let holdShortcutStorageKey = "hold_shortcut"
    private let toggleShortcutStorageKey = "toggle_shortcut"
    private let copyAgainShortcutStorageKey = "copy_again_shortcut"
    private let cancelShortcutStorageKey = "cancel_shortcut"
    private let savedHoldCustomShortcutStorageKey = "saved_hold_custom_shortcut"
    private let savedToggleCustomShortcutStorageKey = "saved_toggle_custom_shortcut"
    private let savedCopyAgainCustomShortcutStorageKey = "saved_copy_again_custom_shortcut"
    private let savedCancelCustomShortcutStorageKey = "saved_cancel_custom_shortcut"
    private let customVocabularyStorageKey = "custom_vocabulary"
    private let wordCorrectionsStorageKey = "word_corrections"
    private let smartCleanupModeStorageKey = "smart_cleanup_mode"
    private let punctuationStyleStorageKey = "punctuation_style"
    private let transcriptionLanguageStorageKey = "transcription_language"
    private let selectedMicrophoneStorageKey = "selected_microphone_id"
    private let customSystemPromptStorageKey = "custom_system_prompt"
    private let customContextPromptStorageKey = "custom_context_prompt"
    private let instructionExecutionGuardEnabledStorageKey = "instruction_execution_guard_enabled"
    private let customSystemPromptLastModifiedStorageKey = "custom_system_prompt_last_modified"
    private let customContextPromptLastModifiedStorageKey = "custom_context_prompt_last_modified"
    private let shortcutStartDelayStorageKey = "shortcut_start_delay"
    private let preserveClipboardStorageKey = "preserve_clipboard"
    private let preserveExactWordingStorageKey = "preserve_exact_wording"
    private let keepDictationInClipboardHistoryStorageKey = "keep_dictation_in_clipboard_history"
    private let pressEnterVoiceCommandStorageKey = "press_enter_voice_command_enabled"
    private let scratchThatCommandStorageKey = "scratch_that_command_enabled"
    private let misheardTermCorrectionStorageKey = "dictation_term_correction_enabled"
    @MainActor private let spellCheck = SpellCheckLookup()
    private let alertSoundsEnabledStorageKey = "alert_sounds_enabled"
    private let soundVolumeStorageKey = "sound_volume"
    private let startSoundNameStorageKey = "start_sound_name"
    private let stopSoundNameStorageKey = "stop_sound_name"
    private let errorSoundNameStorageKey = "error_sound_name"
    private let voiceMacrosStorageKey = "voice_macros"
    private let userTransformsStorageKey = "user_transforms"
    private let wakeCommandsEnabledStorageKey = "wake_commands_enabled"
    private let plainMegaphoneWakeWordEnabledStorageKey = "plain_megaphone_wake_word_enabled"
    private let commandModeEnabledStorageKey = "command_mode_enabled"
    private let commandModeStyleStorageKey = "command_mode_style"
    private let commandModeManualModifierStorageKey = "command_mode_manual_modifier"
    private let outputLanguageStorageKey = "output_language"
    private let writingFormalityByContextStorageKey = "writing_formality_by_context"
    private let dictationAudioInterruptionEnabledStorageKey = "dictation_audio_interruption_enabled"
    private let mouseDictationEnabledStorageKey = "mouse_dictation_enabled"
    private let mouseDictationButtonStorageKey = "mouse_dictation_button"
    private let excludedAppsStorageKey = "excluded_apps"
    private let pasteAfterShortcutReleaseDelay: TimeInterval = 0.03
    private let pressEnterAfterPasteDelay: TimeInterval = 0.08
    private let clipboardRestoreDelay: TimeInterval = 1.0
    let maxPipelineHistoryCount = 20
    private static let trailingPressEnterCommandPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[ \t\r\n,;:\-]+)press[ \t\r\n]+enter[\s\p{P}]*$"#
    )

    @Published var hasCompletedSetup: Bool {
        didSet {
            UserDefaults.standard.set(hasCompletedSetup, forKey: "hasCompletedSetup")
        }
    }

    @Published var holdShortcut: ShortcutBinding {
        didSet {
            persistShortcut(holdShortcut, key: holdShortcutStorageKey)
            restartHotkeyMonitoring()
        }
    }

    @Published var toggleShortcut: ShortcutBinding {
        didSet {
            persistShortcut(toggleShortcut, key: toggleShortcutStorageKey)
            restartHotkeyMonitoring()
        }
    }

    @Published var copyAgainShortcut: ShortcutBinding {
        didSet {
            persistShortcut(copyAgainShortcut, key: copyAgainShortcutStorageKey)
            restartHotkeyMonitoring()
        }
    }

    @Published var cancelShortcut: ShortcutBinding {
        didSet {
            persistShortcut(cancelShortcut, key: cancelShortcutStorageKey)
            restartHotkeyMonitoring()
        }
    }

    @Published private(set) var savedHoldCustomShortcut: ShortcutBinding? {
        didSet {
            persistOptionalShortcut(savedHoldCustomShortcut, key: savedHoldCustomShortcutStorageKey)
        }
    }

    @Published private(set) var savedToggleCustomShortcut: ShortcutBinding? {
        didSet {
            persistOptionalShortcut(savedToggleCustomShortcut, key: savedToggleCustomShortcutStorageKey)
        }
    }

    @Published private(set) var savedCopyAgainCustomShortcut: ShortcutBinding? {
        didSet {
            persistOptionalShortcut(savedCopyAgainCustomShortcut, key: savedCopyAgainCustomShortcutStorageKey)
        }
    }

    @Published var isMouseDictationEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isMouseDictationEnabled, forKey: mouseDictationEnabledStorageKey)
            restartHotkeyMonitoring()
        }
    }

    @Published var mouseDictationButton: Int {
        didSet {
            UserDefaults.standard.set(mouseDictationButton, forKey: mouseDictationButtonStorageKey)
            restartHotkeyMonitoring()
        }
    }

    /// Apps that ignore Megaphone's dictation shortcuts entirely: while one of
    /// them is frontmost nothing starts and the keys are never swallowed. The
    /// shortcut gate reads this list live, so no hotkey restart is needed.
    @Published private(set) var excludedApps: [ExcludedApp] {
        didSet {
            if let data = ExcludedAppList.encoded(excludedApps) {
                UserDefaults.standard.set(data, forKey: excludedAppsStorageKey)
            }
        }
    }

    @Published private(set) var savedCancelCustomShortcut: ShortcutBinding? {
        didSet {
            persistOptionalShortcut(savedCancelCustomShortcut, key: savedCancelCustomShortcutStorageKey)
        }
    }

    @Published var isCommandModeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isCommandModeEnabled, forKey: commandModeEnabledStorageKey)
            restartHotkeyMonitoring()
        }
    }

    @Published var commandModeStyle: CommandModeStyle {
        didSet {
            UserDefaults.standard.set(commandModeStyle.rawValue, forKey: commandModeStyleStorageKey)
            restartHotkeyMonitoring()
        }
    }

    @Published private(set) var commandModeManualModifier: CommandModeManualModifier {
        didSet {
            UserDefaults.standard.set(commandModeManualModifier.rawValue, forKey: commandModeManualModifierStorageKey)
            restartHotkeyMonitoring()
        }
    }

    @Published var customVocabulary: String {
        didSet {
            UserDefaults.standard.set(customVocabulary, forKey: customVocabularyStorageKey)
            for term in customVocabulary.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline }) {
                _ = try? DictionaryStore.shared.addManual(String(term))
            }
        }
    }

    private var dictionaryVocabulary: String {
        DictionaryStore.shared.activeTermsText
    }

    var speechRecognitionVocabulary: String {
        // Bias the recogniser toward the user's dictionary plus the context
        // packs active for whatever app they're dictating into (software pack
        // in VS Code, design in Figma…), so jargon is right before it's
        // misheard — not only in meetings.
        // The page URL comes from the latest capture (the hotkey's, just
        // before recording starts) rather than a blocking read here.
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let packs = ContextPackStore.shared.resolved(forApp: bundleID, url: AppContextService.recentDocumentURL(forBundleID: bundleID))
        let dictionary = DictionaryStore.shared
        var terms = PackResolver.biasingTerms(
            manual: dictionary.activeManualTerms,
            packs: packs,
            learned: dictionary.activeLearnedTerms,
            limit: 55
        )
        if wakeCommandsEnabled { terms += WakePhraseMatcher.recognitionHints }
        return terms.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    @Published var wordCorrections: String {
        didSet {
            UserDefaults.standard.set(wordCorrections, forKey: wordCorrectionsStorageKey)
        }
    }

    /// Whether dictated text is checked against the Dictionary and the active
    /// context packs for misheard terms ("fresh disk" -> "Freshdesk").
    @Published var misheardTermCorrectionEnabled: Bool {
        didSet {
            UserDefaults.standard.set(misheardTermCorrectionEnabled, forKey: misheardTermCorrectionStorageKey)
        }
    }

    /// Fixes misheard terms in dictated text. Only words the user added to
    /// their Dictionary and the context packs active for the target app are
    /// replacement targets — never auto-learned words, which stay recogniser
    /// hints. `TermCorrector` leaves correctly spelled words alone.
    ///
    /// The active packs' curated aliases run first ("cloud code" -> "Claude
    /// Code" in a terminal): exact phrases made of real words, which the
    /// corrector rightly never rewrites. The user's own Exact Corrections
    /// have already run, and an alias never claims a phrase they wrote a
    /// rule for.
    private func correctMisheardTerms(in text: String, bundleID: String?, documentURL: String?) async -> String {
        guard misheardTermCorrectionEnabled else { return text }
        // NSSpellChecker is AppKit, so the lookups happen on the main actor;
        // the matching itself stays off it.
        let (aliased, userTerms, packTerms, unknown, everydayTerms) = await MainActor.run {
            () -> (String, [String], [String], Set<String>, Set<String>) in
            let userTerms = DictionaryStore.shared.activeManualTerms
            let packs = ContextPackStore.shared.resolved(forApp: bundleID, url: documentURL)
            let aliased = TranscriptTidier.apply(
                corrections: PackResolver.aliasCorrections(
                    packs: packs,
                    userCorrections: TranscriptTidier.CorrectionMapping.parse(wordCorrections)
                ),
                to: text
            )
            let packTerms = PackResolver.mergedTerms(dictionary: [], packs: packs, limit: 600)
            guard !userTerms.isEmpty || !packTerms.isEmpty else { return (aliased, [], [], [], []) }
            var unknown = wordsUnknownToSpellChecker(in: aliased)
            let words = Set(aliased.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            if !TermCorrector.spellCheckIsInformative(unknownWords: unknown.count, totalWords: words.count) {
                // Dictating in a language the spell checker is not set up
                // for: nothing in the text counts as misheard.
                unknown = []
            }
            return (aliased, userTerms, packTerms, unknown, everydayPackTerms(in: packTerms))
        }
        guard !userTerms.isEmpty || !packTerms.isEmpty else { return aliased }
        return TermCorrector.correct(
            aliased,
            userTerms: userTerms,
            packTerms: packTerms,
            isOrdinary: { !unknown.contains($0) },
            isEverydayTerm: { everydayTerms.contains($0) }
        )
    }

    /// The single-word pack terms the spell checker knows (see `SpellCheckLookup`).
    @MainActor
    private func everydayPackTerms(in packTerms: [String]) -> Set<String> {
        spellCheck.everydayPackTerms(in: packTerms, languagePreference: transcriptionLanguage)
    }

    /// Every word in `text` the system spell checker does not recognise, in
    /// the dictation language (see `SpellCheckLookup`).
    @MainActor
    private func wordsUnknownToSpellChecker(in text: String) -> Set<String> {
        spellCheck.unknownWords(in: text, languagePreference: transcriptionLanguage)
    }

    /// One-time tidy of words the Dictionary learned before the learner's
    /// hygiene rules, judged with the same spell check it now uses.
    @MainActor
    func cleanUpLearnedDictionaryIfNeeded() {
        DictionaryStore.shared.cleanUpLearnedEntriesIfNeeded { terms in
            let unknown = wordsUnknownToSpellChecker(
                in: DictionaryTermLearner.spellCheckInput(for: terms.joined(separator: " "))
            )
            return { !unknown.contains($0) }
        }
    }

    @Published var smartCleanupMode: SmartCleanupMode {
        didSet {
            UserDefaults.standard.set(smartCleanupMode.rawValue, forKey: smartCleanupModeStorageKey)
            preserveExactWording = smartCleanupMode == .exact
        }
    }

    @Published var punctuationStyle: TranscriptTidier.PunctuationStyle {
        didSet {
            UserDefaults.standard.set(punctuationStyle.rawValue, forKey: punctuationStyleStorageKey)
        }
    }

    @Published var transcriptionLanguage: String {
        didSet {
            let normalized = Self.normalizeTranscriptionLanguage(transcriptionLanguage)
            if normalized != transcriptionLanguage {
                transcriptionLanguage = normalized
                return
            }
            UserDefaults.standard.set(normalized, forKey: transcriptionLanguageStorageKey)
            let manager = speechModelManager
            Task { @MainActor in
                manager.refresh(localePreference: normalized)
            }
        }
    }

    /// Locales the on-device speech model supports, for the settings picker.
    /// Loaded asynchronously from `SpeechTranscriber.supportedLocales`.
    @Published var transcriptionLanguageOptions: [(code: String, name: String)] = [
        ("auto", "Auto (System Language)")
    ]

    /// Install/download state of the on-device speech model for the selected
    /// language, surfaced in Settings and Setup.
    let speechModelManager = SpeechModelManager()

    @Published var customSystemPrompt: String {
        didSet {
            UserDefaults.standard.set(customSystemPrompt, forKey: customSystemPromptStorageKey)
        }
    }

    @Published var customContextPrompt: String {
        didSet {
            UserDefaults.standard.set(customContextPrompt, forKey: customContextPromptStorageKey)
        }
    }

    @Published var instructionExecutionGuardEnabled: Bool {
        didSet {
            UserDefaults.standard.set(
                instructionExecutionGuardEnabled,
                forKey: instructionExecutionGuardEnabledStorageKey
            )
        }
    }

    @Published var customSystemPromptLastModified: String {
        didSet {
            UserDefaults.standard.set(customSystemPromptLastModified, forKey: customSystemPromptLastModifiedStorageKey)
        }
    }

    @Published var customContextPromptLastModified: String {
        didSet {
            UserDefaults.standard.set(customContextPromptLastModified, forKey: customContextPromptLastModifiedStorageKey)
        }
    }

    @Published var outputLanguage: String {
        didSet {
            UserDefaults.standard.set(outputLanguage, forKey: outputLanguageStorageKey)
        }
    }

    /// Writing-style dial per writing-context bucket, keyed by
    /// `AppWritingContext.rawValue` with `WritingFormality.rawValue` values.
    /// Missing entries mean `.balanced` (the current behavior). Code and
    /// terminal apps are exempt and never consult this.
    @Published var writingFormalityByContext: [String: String] {
        didSet {
            UserDefaults.standard.set(writingFormalityByContext, forKey: writingFormalityByContextStorageKey)
        }
    }

    func writingFormality(for context: AppWritingContext) -> WritingFormality {
        guard context != .codeOrTerminal else { return .balanced }
        return WritingFormality(rawValue: writingFormalityByContext[context.rawValue] ?? "") ?? .balanced
    }

    func setWritingFormality(_ formality: WritingFormality, for context: AppWritingContext) {
        writingFormalityByContext[context.rawValue] = formality.rawValue
    }

    @Published var shortcutStartDelay: TimeInterval {
        didSet {
            UserDefaults.standard.set(shortcutStartDelay, forKey: shortcutStartDelayStorageKey)
        }
    }

    @Published var dictationAudioInterruptionEnabled: Bool {
        didSet {
            UserDefaults.standard.set(
                dictationAudioInterruptionEnabled,
                forKey: dictationAudioInterruptionEnabledStorageKey
            )
        }
    }

    @Published var preserveClipboard: Bool {
        didSet {
            UserDefaults.standard.set(preserveClipboard, forKey: preserveClipboardStorageKey)
        }
    }

    @Published var preserveExactWording: Bool {
        didSet {
            UserDefaults.standard.set(preserveExactWording, forKey: preserveExactWordingStorageKey)
        }
    }

    @Published var keepDictationInClipboardHistory: Bool {
        didSet {
            UserDefaults.standard.set(keepDictationInClipboardHistory, forKey: keepDictationInClipboardHistoryStorageKey)
        }
    }

    @Published var isPressEnterVoiceCommandEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isPressEnterVoiceCommandEnabled, forKey: pressEnterVoiceCommandStorageKey)
        }
    }

    @Published var isScratchThatCommandEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isScratchThatCommandEnabled, forKey: scratchThatCommandStorageKey)
        }
    }

    @Published var alertSoundsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(alertSoundsEnabled, forKey: alertSoundsEnabledStorageKey)
        }
    }

    @Published var soundVolume: Float {
        didSet {
            UserDefaults.standard.set(soundVolume, forKey: soundVolumeStorageKey)
        }
    }

    @Published var startSoundName: String {
        didSet {
            UserDefaults.standard.set(startSoundName, forKey: startSoundNameStorageKey)
        }
    }

    @Published var stopSoundName: String {
        didSet {
            UserDefaults.standard.set(stopSoundName, forKey: stopSoundNameStorageKey)
        }
    }

    @Published var errorSoundName: String {
        didSet {
            UserDefaults.standard.set(errorSoundName, forKey: errorSoundNameStorageKey)
        }
    }

    private var precomputedMacros: [PrecomputedMacro] = []

    @Published var voiceMacros: [VoiceMacro] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(voiceMacros) {
                UserDefaults.standard.set(data, forKey: voiceMacrosStorageKey)
            }
            precomputeMacros()
        }
    }

    @Published var userTransforms: [Transform] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(userTransforms) {
                UserDefaults.standard.set(data, forKey: userTransformsStorageKey)
            }
        }
    }

    /// Built-in transforms merged with the user's own; a user transform
    /// shadows a built-in with the same name.
    var transforms: [Transform] {
        TransformStore.resolved(userTransforms: userTransforms)
    }

    @Published var plainMegaphoneWakeWordEnabled: Bool {
        didSet {
            UserDefaults.standard.set(plainMegaphoneWakeWordEnabled, forKey: plainMegaphoneWakeWordEnabledStorageKey)
        }
    }

    @Published var wakeCommandsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(wakeCommandsEnabled, forKey: wakeCommandsEnabledStorageKey)
        }
    }

    @Published var isRecording = false {
        didSet {
            guard oldValue != isRecording else { return }
            AppState.writeRecordingStateFlag(isRecording)
        }
    }
    @Published var isTranscribing = false
    @Published var retryingItemIDs: Set<UUID> = []
    @Published var lastTranscript: String = ""
    @Published var errorMessage: String?
    @Published var statusText: String = "Ready"
    @Published var hasAccessibility = false
    @Published var hotkeyMonitoringErrorMessage: String?
    @Published var isDebugOverlayActive = false
    @Published var selectedSettingsTab: SettingsTab? = .general
    @Published var pipelineHistory: [PipelineHistoryItem] = []
    @Published var debugStatusMessage = "Idle"
    @Published var debugShowsUpdateReminderAfterDictation = false
    @Published var lastRawTranscript = ""
    @Published var lastPostProcessedTranscript = ""
    @Published var lastPostProcessingPrompt = ""
    @Published var lastContextSummary = ""
    @Published var lastPostProcessingStatus = ""
    @Published var lastContextScreenshotDataURL: String? = nil
    @Published var lastContextScreenshotStatus = "No screenshot"
    @Published var lastContextAppName: String = ""
    @Published var lastContextBundleIdentifier: String = ""
    @Published var lastContextWindowTitle: String = ""
    @Published var lastContextSelectedText: String = ""
    @Published var lastContextLLMPrompt: String = ""
    @Published var hasScreenRecordingPermission = false
    @Published var launchAtLogin: Bool {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    @Published var selectedMicrophoneID: String {
        didSet {
            UserDefaults.standard.set(selectedMicrophoneID, forKey: selectedMicrophoneStorageKey)
        }
    }
    @Published var availableMicrophones: [AudioDevice] = []

    let audioRecorder = AudioRecorder()
    let hotkeyManager = HotkeyManager()
    let overlayManager = RecordingOverlayManager()
    private var accessibilityTimer: Timer?
    private var audioLevelCancellable: AnyCancellable?
    private var debugOverlayTimer: Timer?
    private var recordingInitializationTimer: DispatchSourceTimer?
    private var transcriptionTask: Task<Void, Never>?
    private var transcribingAudioFileName: String?
    private let contextService = AppContextService()
    private var contextCaptureTask: Task<AppContext?, Never>?
    private var capturedContext: AppContext?
    private var audioDeviceObservers: [NSObjectProtocol] = []
    private var needsMicrophoneRefreshAfterRecording = false
    private let pipelineHistoryStore = PipelineHistoryStore()
    private let shortcutSessionController = DictationShortcutSessionController()
    private var activeRecordingTriggerMode: RecordingTriggerMode?
    private var currentSessionIntent: SessionIntent = .dictation
    private var pendingSelectionSnapshot: AppSelectionSnapshot?
    private var pendingManualCommandInvocation = false
    private var pendingShortcutStartTask: Task<Void, Never>?
    private var pendingShortcutStartMode: RecordingTriggerMode?
    private var nativeStreamingSession: SpeechAnalyzerStreamingSession?
    /// Smart cleanup of finished sentences while this dictation is spoken.
    private var streamingSmartCleanup: StreamingSmartCleanup?
    private var smartCleanupSessionID: UUID?
    private var automaticTerminationDisabled = false
    private var activeAudioInterruption: ActiveAudioInterruption?
    private var pendingOverlayDismissToken: UUID?
    private var shouldMonitorHotkeys = false
    private var isCapturingShortcut = false
    private var isAwaitingMicrophonePermission = false
    /// True from the configured mouse button's down until its up (or until
    /// something else ends the session first). Gates which otherMouse events
    /// the tap consumes and whether the up should stop dictation.
    private var isMouseHoldSessionActive = false
    private var pendingMicrophonePermissionTriggerMode: RecordingTriggerMode?
    private var pendingMicrophonePermissionSelectionSnapshot: AppSelectionSnapshot?
    private var pendingMicrophonePermissionManualCommandRequested: Bool?
    private let postTranscriptionUpdateReminderDuration: TimeInterval = 7
    private let wakeCommandPreviousTextWindow: TimeInterval = 120
    /// History entries recorded at or before this instant are ignored when
    /// looking up the previously inserted dictation. Set after "scratch that"
    /// deletes text so a repeated scratch (or a wake command) cannot act on
    /// the already-deleted dictation again.
    private var previousDictationInvalidatedAt: Date?

    init() {
        UserDefaults.standard.removeObject(forKey: "force_http2_transcription")
        let hasCompletedSetup = UserDefaults.standard.bool(forKey: "hasCompletedSetup")
        let shortcuts = Self.loadShortcutConfiguration(
            holdKey: holdShortcutStorageKey,
            toggleKey: toggleShortcutStorageKey,
            copyAgainKey: copyAgainShortcutStorageKey,
            cancelKey: cancelShortcutStorageKey
        )
        let savedHoldCustomShortcut = Self.loadSavedCustomShortcut(
            forKey: savedHoldCustomShortcutStorageKey,
            fallback: shortcuts.hold.isCustom ? shortcuts.hold : nil
        )
        let savedToggleCustomShortcut = Self.loadSavedCustomShortcut(
            forKey: savedToggleCustomShortcutStorageKey,
            fallback: shortcuts.toggle.isCustom ? shortcuts.toggle : nil
        )
        let savedCopyAgainCustomShortcut = Self.loadSavedCustomShortcut(
            forKey: savedCopyAgainCustomShortcutStorageKey,
            fallback: shortcuts.copyAgain.isCustom ? shortcuts.copyAgain : nil
        )
        let savedCancelCustomShortcut = Self.loadSavedCustomShortcut(
            forKey: savedCancelCustomShortcutStorageKey,
            fallback: shortcuts.cancel != .defaultCancel ? shortcuts.cancel : nil
        )
        let customVocabulary = UserDefaults.standard.string(forKey: customVocabularyStorageKey) ?? ""
        let wordCorrections = UserDefaults.standard.string(forKey: wordCorrectionsStorageKey) ?? ""
        let transcriptionLanguage = Self.normalizeTranscriptionLanguage(
            UserDefaults.standard.string(forKey: transcriptionLanguageStorageKey) ?? ""
        )
        let customSystemPrompt = UserDefaults.standard.string(forKey: customSystemPromptStorageKey) ?? ""
        let customContextPrompt = UserDefaults.standard.string(forKey: customContextPromptStorageKey) ?? ""
        let instructionExecutionGuardEnabled = UserDefaults.standard.object(
            forKey: instructionExecutionGuardEnabledStorageKey
        ) == nil
            ? true
            : UserDefaults.standard.bool(forKey: instructionExecutionGuardEnabledStorageKey)
        let customSystemPromptLastModified = UserDefaults.standard.string(forKey: customSystemPromptLastModifiedStorageKey) ?? ""
        let customContextPromptLastModified = UserDefaults.standard.string(forKey: customContextPromptLastModifiedStorageKey) ?? ""
        let outputLanguage = UserDefaults.standard.string(forKey: outputLanguageStorageKey) ?? ""
        let writingFormalityByContext = UserDefaults.standard
            .dictionary(forKey: writingFormalityByContextStorageKey) as? [String: String] ?? [:]
        let shortcutStartDelay = max(0, UserDefaults.standard.double(forKey: shortcutStartDelayStorageKey))
        let isCommandModeEnabled = UserDefaults.standard.object(forKey: commandModeEnabledStorageKey) == nil
            ? false
            : UserDefaults.standard.bool(forKey: commandModeEnabledStorageKey)
        let commandModeStyle = CommandModeStyle(
            rawValue: UserDefaults.standard.string(forKey: commandModeStyleStorageKey) ?? ""
        ) ?? .automatic
        let commandModeManualModifier = CommandModeManualModifier(
            rawValue: UserDefaults.standard.string(forKey: commandModeManualModifierStorageKey) ?? ""
        ) ?? .option
        let isMouseDictationEnabled = UserDefaults.standard.bool(forKey: mouseDictationEnabledStorageKey)
        let mouseDictationButton = MouseDictationButton.normalized(
            UserDefaults.standard.object(forKey: mouseDictationButtonStorageKey) as? Int
                ?? MouseDictationButton.defaultButtonNumber
        )
        let excludedApps = ExcludedAppList.decoded(
            UserDefaults.standard.data(forKey: excludedAppsStorageKey)
        )
        let preserveClipboard = UserDefaults.standard.object(forKey: preserveClipboardStorageKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: preserveClipboardStorageKey)
        let preserveExactWording = UserDefaults.standard.bool(forKey: preserveExactWordingStorageKey)
        let smartCleanupMode = SmartCleanupMode(
            rawValue: UserDefaults.standard.string(forKey: smartCleanupModeStorageKey) ?? ""
        ) ?? (preserveExactWording ? .exact : .smart)
        let punctuationStyle = TranscriptTidier.PunctuationStyle(
            rawValue: UserDefaults.standard.string(forKey: punctuationStyleStorageKey) ?? ""
        ) ?? .standard
        let keepDictationInClipboardHistory = UserDefaults.standard.bool(forKey: keepDictationInClipboardHistoryStorageKey)
        let dictationAudioInterruptionEnabled = UserDefaults.standard.bool(
            forKey: dictationAudioInterruptionEnabledStorageKey
        )
        let isPressEnterVoiceCommandEnabled = UserDefaults.standard.object(forKey: pressEnterVoiceCommandStorageKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: pressEnterVoiceCommandStorageKey)
        let isScratchThatCommandEnabled = UserDefaults.standard.object(forKey: scratchThatCommandStorageKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: scratchThatCommandStorageKey)
        let misheardTermCorrectionEnabled = UserDefaults.standard.object(forKey: misheardTermCorrectionStorageKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: misheardTermCorrectionStorageKey)
        let soundVolume: Float = UserDefaults.standard.object(forKey: soundVolumeStorageKey) != nil
            ? UserDefaults.standard.float(forKey: soundVolumeStorageKey) : 1.0
        let alertSoundsEnabled = UserDefaults.standard.object(forKey: alertSoundsEnabledStorageKey) != nil
            ? UserDefaults.standard.bool(forKey: alertSoundsEnabledStorageKey)
            : soundVolume > 0
        let startSoundName = UserDefaults.standard.string(forKey: startSoundNameStorageKey) ?? "Tink"
        let stopSoundName = UserDefaults.standard.string(forKey: stopSoundNameStorageKey) ?? "Pop"
        let errorSoundName = UserDefaults.standard.string(forKey: errorSoundNameStorageKey) ?? "Basso"
        
        let initialMacros: [VoiceMacro]
        if let data = UserDefaults.standard.data(forKey: "voice_macros"),
           let decoded = try? JSONDecoder().decode([VoiceMacro].self, from: data) {
            initialMacros = decoded
        } else {
            initialMacros = []
        }
        let initialUserTransforms: [Transform]
        if let data = UserDefaults.standard.data(forKey: "user_transforms"),
           let decoded = try? JSONDecoder().decode([Transform].self, from: data) {
            initialUserTransforms = decoded
        } else {
            initialUserTransforms = []
        }
        let plainMegaphoneWakeWordEnabled = UserDefaults.standard.bool(
            forKey: plainMegaphoneWakeWordEnabledStorageKey
        )
        let wakeCommandsEnabled = UserDefaults.standard.object(forKey: wakeCommandsEnabledStorageKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: wakeCommandsEnabledStorageKey)

        let initialAccessibility = AXIsProcessTrusted()
        let initialScreenCapturePermission = CGPreflightScreenCaptureAccess()
        var removedAudioFileNames: [String] = []
        do {
            removedAudioFileNames = try pipelineHistoryStore.trim(to: maxPipelineHistoryCount)
        } catch {
            print("Failed to trim pipeline history during init: \(error)")
        }
        for audioFileName in removedAudioFileNames {
            Self.deleteAudioFile(audioFileName)
        }
        let savedHistory = pipelineHistoryStore.loadAllHistory()

        let selectedMicrophoneID = UserDefaults.standard.string(forKey: selectedMicrophoneStorageKey) ?? "default"

        self.hasCompletedSetup = hasCompletedSetup
        self.holdShortcut = shortcuts.hold
        self.toggleShortcut = shortcuts.toggle
        self.copyAgainShortcut = shortcuts.copyAgain
        self.cancelShortcut = shortcuts.cancel
        self.savedHoldCustomShortcut = savedHoldCustomShortcut.binding
        self.savedToggleCustomShortcut = savedToggleCustomShortcut.binding
        self.savedCopyAgainCustomShortcut = savedCopyAgainCustomShortcut.binding
        self.savedCancelCustomShortcut = savedCancelCustomShortcut.binding
        self.isCommandModeEnabled = isCommandModeEnabled
        self.commandModeStyle = commandModeStyle
        self.commandModeManualModifier = commandModeManualModifier
        self.isMouseDictationEnabled = isMouseDictationEnabled
        self.mouseDictationButton = mouseDictationButton
        self.excludedApps = excludedApps
        self.customVocabulary = customVocabulary
        self.wordCorrections = wordCorrections
        self.smartCleanupMode = smartCleanupMode
        self.punctuationStyle = punctuationStyle
        self.transcriptionLanguage = transcriptionLanguage
        self.customSystemPrompt = customSystemPrompt
        self.customContextPrompt = customContextPrompt
        self.instructionExecutionGuardEnabled = instructionExecutionGuardEnabled
        self.customSystemPromptLastModified = customSystemPromptLastModified
        self.customContextPromptLastModified = customContextPromptLastModified
        self.outputLanguage = outputLanguage
        self.writingFormalityByContext = writingFormalityByContext
        self.shortcutStartDelay = shortcutStartDelay
        self.preserveClipboard = preserveClipboard
        self.preserveExactWording = smartCleanupMode == .exact
        self.keepDictationInClipboardHistory = keepDictationInClipboardHistory
        self.dictationAudioInterruptionEnabled = dictationAudioInterruptionEnabled
        self.isPressEnterVoiceCommandEnabled = isPressEnterVoiceCommandEnabled
        self.isScratchThatCommandEnabled = isScratchThatCommandEnabled
        self.misheardTermCorrectionEnabled = misheardTermCorrectionEnabled
        self.alertSoundsEnabled = alertSoundsEnabled
        self.soundVolume = soundVolume
        self.startSoundName = startSoundName
        self.stopSoundName = stopSoundName
        self.errorSoundName = errorSoundName
        self.voiceMacros = initialMacros
        self.userTransforms = initialUserTransforms
        self.wakeCommandsEnabled = wakeCommandsEnabled
        self.plainMegaphoneWakeWordEnabled = plainMegaphoneWakeWordEnabled
        self.pipelineHistory = savedHistory
        self.hasAccessibility = initialAccessibility
        self.hasScreenRecordingPermission = initialScreenCapturePermission
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
        self.selectedMicrophoneID = selectedMicrophoneID
        self.precomputeMacros()

        refreshAvailableMicrophones()
        installAudioDeviceObservers()

        if shortcuts.didUpdateHoldStoredValue {
            persistShortcut(shortcuts.hold, key: holdShortcutStorageKey)
        }
        if shortcuts.didUpdateToggleStoredValue {
            persistShortcut(shortcuts.toggle, key: toggleShortcutStorageKey)
        }
        if shortcuts.didUpdateCopyAgainStoredValue {
            persistShortcut(shortcuts.copyAgain, key: copyAgainShortcutStorageKey)
        }
        if shortcuts.didUpdateCancelStoredValue {
            persistShortcut(shortcuts.cancel, key: cancelShortcutStorageKey)
        }
        if savedHoldCustomShortcut.didUpdateStoredValue {
            persistOptionalShortcut(savedHoldCustomShortcut.binding, key: savedHoldCustomShortcutStorageKey)
        }
        if savedToggleCustomShortcut.didUpdateStoredValue {
            persistOptionalShortcut(savedToggleCustomShortcut.binding, key: savedToggleCustomShortcutStorageKey)
        }
        if savedCopyAgainCustomShortcut.didUpdateStoredValue {
            persistOptionalShortcut(savedCopyAgainCustomShortcut.binding, key: savedCopyAgainCustomShortcutStorageKey)
        }
        if savedCancelCustomShortcut.didUpdateStoredValue {
            persistOptionalShortcut(savedCancelCustomShortcut.binding, key: savedCancelCustomShortcutStorageKey)
        }

        overlayManager.onStopButtonPressed = { [weak self] in
            DispatchQueue.main.async {
                self?.handleOverlayStopButtonPressed()
            }
        }
        overlayManager.onUpdateOverlayPressed = { [weak self] in
            DispatchQueue.main.async {
                self?.handleUpdateOverlayPressed()
            }
        }

        // Clear any stale recording flag left over from an unclean exit.
        AppState.writeRecordingStateFlag(false)

        // Populate the on-device speech locale picker and current model
        // status; both come from async Speech framework APIs.
        Task { @MainActor [weak self] in
            let options = await SpeechLocaleResolver.pickerOptions()
            guard let self else { return }
            self.transcriptionLanguageOptions = options
            // Migrate legacy stored preferences (bare ISO codes like "en",
            // "hinglish"/"gujlish") to the BCP-47 tags the picker uses, so
            // upgrading users keep a valid selection.
            if !options.contains(where: { $0.code == self.transcriptionLanguage }) {
                if let resolved = try? await SpeechLocaleResolver.resolve(preference: self.transcriptionLanguage) {
                    self.transcriptionLanguage = resolved.identifier(.bcp47)
                } else {
                    self.transcriptionLanguage = "auto"
                }
            }
            self.speechModelManager.refresh(localePreference: self.transcriptionLanguage)
        }
    }

    deinit {
        removeAudioDeviceObservers()
        AppState.writeRecordingStateFlag(false)
    }

    private func removeAudioDeviceObservers() {
        let notificationCenter = NotificationCenter.default
        for observer in audioDeviceObservers {
            notificationCenter.removeObserver(observer)
        }
        audioDeviceObservers.removeAll()
    }

    private struct StoredShortcutConfiguration {
        let hold: ShortcutBinding
        let toggle: ShortcutBinding
        let copyAgain: ShortcutBinding
        let cancel: ShortcutBinding
        let didUpdateHoldStoredValue: Bool
        let didUpdateToggleStoredValue: Bool
        let didUpdateCopyAgainStoredValue: Bool
        let didUpdateCancelStoredValue: Bool
    }

    private struct StoredOptionalShortcut {
        let binding: ShortcutBinding?
        let didUpdateStoredValue: Bool
    }

    private struct StoredShortcutLoadResult {
        let binding: ShortcutBinding?
        let hadStoredValue: Bool
        let didNormalize: Bool
    }

    private static func loadShortcutConfiguration(
        holdKey: String,
        toggleKey: String,
        copyAgainKey: String,
        cancelKey: String
    ) -> StoredShortcutConfiguration {
        let legacyPreset = ShortcutPreset(
            rawValue: UserDefaults.standard.string(forKey: "hotkey_option") ?? ShortcutPreset.fnKey.rawValue
        ) ?? .fnKey
        let hold = legacyPreset.binding
        let toggle = hold.withAddedModifiers(.command)
        let storedHold = loadShortcut(forKey: holdKey)
        let storedToggle = loadShortcut(forKey: toggleKey)
        let storedCopyAgain = loadShortcut(forKey: copyAgainKey)
        let storedCancel = loadShortcut(forKey: cancelKey)
        let cancel = ShortcutBinding.sanitizedCancelBinding(storedCancel.binding)
        return StoredShortcutConfiguration(
            hold: storedHold.binding ?? hold,
            toggle: storedToggle.binding ?? toggle,
            copyAgain: storedCopyAgain.binding ?? .disabled,
            cancel: cancel,
            didUpdateHoldStoredValue: storedHold.binding == nil || storedHold.didNormalize,
            didUpdateToggleStoredValue: storedToggle.binding == nil || storedToggle.didNormalize,
            didUpdateCopyAgainStoredValue: storedCopyAgain.didNormalize,
            didUpdateCancelStoredValue: storedCancel.didNormalize
                || (storedCancel.binding != nil && cancel != storedCancel.binding)
        )
    }

    private static func loadShortcut(forKey key: String) -> StoredShortcutLoadResult {
        guard let data = UserDefaults.standard.data(forKey: key) else {
            return StoredShortcutLoadResult(binding: nil, hadStoredValue: false, didNormalize: false)
        }
        guard let decoded = try? JSONDecoder().decode(ShortcutBinding.self, from: data) else {
            return StoredShortcutLoadResult(binding: nil, hadStoredValue: true, didNormalize: false)
        }
        let normalized = decoded.normalizedForStorageMigration()
        return StoredShortcutLoadResult(
            binding: normalized,
            hadStoredValue: true,
            didNormalize: normalized != decoded
        )
    }

    private static func loadSavedCustomShortcut(
        forKey key: String,
        fallback: ShortcutBinding?
    ) -> StoredOptionalShortcut {
        let stored = loadShortcut(forKey: key)
        if let binding = stored.binding {
            return StoredOptionalShortcut(binding: binding, didUpdateStoredValue: stored.didNormalize)
        }

        return StoredOptionalShortcut(
            binding: fallback,
            didUpdateStoredValue: stored.hadStoredValue || fallback != nil
        )
    }

    /// Keeps the stored language preference tidy. Values are validated
    /// against the on-device model's supported locales at resolution time
    /// (`SpeechLocaleResolver`), so this only canonicalizes "empty means
    /// auto" and legacy lowercase codes written by earlier versions.
    private static func normalizeTranscriptionLanguage(_ language: String) -> String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "auto" : trimmed
    }

    /// Transcribe a recorded audio file with the on-device speech model,
    /// biased toward the user's custom vocabulary.
    func transcribeAudioFile(_ fileURL: URL) async throws -> String {
        try await SpeechAnalyzerService.transcribe(
            fileURL: fileURL,
            localePreference: transcriptionLanguage,
            vocabulary: speechRecognitionVocabulary
        )
    }

    private func persistShortcut(_ binding: ShortcutBinding, key: String) {
        let normalizedBinding = binding.normalizedForStorageMigration()
        guard let data = try? JSONEncoder().encode(normalizedBinding) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    private func persistOptionalShortcut(_ binding: ShortcutBinding?, key: String) {
        guard let binding else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        persistShortcut(binding, key: key)
    }

    struct SavedAudioFile {
        let fileName: String
        let fileURL: URL
    }

    static func audioStorageDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appName = AppName.displayName
        let audioDir = appSupport.appendingPathComponent("\(appName)/audio", isDirectory: true)
        if !FileManager.default.fileExists(atPath: audioDir.path) {
            try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        }
        return audioDir
    }

    /// URL of the flag file written while Megaphone is actively recording.
    ///
    /// External tools (voice assistants, TTS barge-in pipelines, conversation
    /// apps) can poll this file to know when the user is dictating. The file
    /// exists while `isRecording` is true and is removed when it flips false.
    /// Contents are the UNIX timestamp (seconds, float) of when recording
    /// started — useful for stale-flag detection after an unclean exit.
    ///
    /// Path: `~/Library/Application Support/Megaphone/is-recording`
    /// (or `Megaphone Dev/is-recording` when running the dev bundle).
    static func recordingStateFlagURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Megaphone"
        return appSupport.appendingPathComponent("\(appName)/is-recording")
    }

    /// Serial queue that owns every flag-file I/O so the recording
    /// start/stop hot path never blocks on disk.
    private static let recordingStateFlagQueue = DispatchQueue(
        label: "com.kuberwastaken.megaphone.recording-state-flag"
    )

    /// Write or clear the `is-recording` flag file. Called from the
    /// `isRecording` didSet. Dispatches to a background queue so disk
    /// I/O never adds latency to recording start/stop. Failures are
    /// swallowed — this is advisory IPC and must never interrupt the
    /// recording pipeline.
    static func writeRecordingStateFlag(_ recording: Bool) {
        let timestamp = recording ? String(Date().timeIntervalSince1970) : nil
        recordingStateFlagQueue.async {
            let url = recordingStateFlagURL()
            if let timestamp {
                let dir = url.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? timestamp.write(to: url, atomically: true, encoding: .utf8)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static func saveAudioFile(from tempURL: URL) -> SavedAudioFile? {
        let fileName = UUID().uuidString + ".wav"
        let destURL = audioStorageDirectory().appendingPathComponent(fileName)
        do {
            try FileManager.default.copyItem(at: tempURL, to: destURL)
            return SavedAudioFile(fileName: fileName, fileURL: destURL)
        } catch {
            os_log(
                .error,
                log: recordingLog,
                "failed to persist audio file %{public}@ from %{public}@ to %{public}@ : %{public}@",
                fileName,
                tempURL.path,
                destURL.path,
                error.localizedDescription
            )
            return nil
        }
    }

    private static func deleteAudioFile(_ fileName: String) {
        let fileURL = audioStorageDirectory().appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: fileURL)
    }

    func clearPipelineHistory() {
        do {
            let removedAudioFileNames = try pipelineHistoryStore.clearAll()
            for audioFileName in removedAudioFileNames {
                Self.deleteAudioFile(audioFileName)
            }
            pipelineHistory = []
        } catch {
            errorMessage = "Unable to clear run history: \(error.localizedDescription)"
        }
    }

    func deleteHistoryEntry(id: UUID) {
        guard let index = pipelineHistory.firstIndex(where: { $0.id == id }) else { return }
        do {
            if let audioFileName = try pipelineHistoryStore.delete(id: id) {
                Self.deleteAudioFile(audioFileName)
            }
            pipelineHistory.remove(at: index)
        } catch {
            errorMessage = "Unable to delete run history entry: \(error.localizedDescription)"
        }
    }

    func retryTranscription(item: PipelineHistoryItem) {
        guard let audioFileName = item.audioFileName else { return }
        guard !retryingItemIDs.contains(item.id) else { return }

        retryingItemIDs.insert(item.id)

        let audioURL = Self.audioStorageDirectory().appendingPathComponent(audioFileName)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            retryingItemIDs.remove(item.id)
            errorMessage = "Audio file not found for retry."
            return
        }

        let restoredContext = AppContext(
            appName: nil,
            bundleIdentifier: nil,
            windowTitle: nil,
            selectedText: nil,
            textBeforeCaret: nil,
            currentActivity: item.contextSummary
        )

        let capturedCustomVocabulary = dictionaryVocabulary
        let capturedCustomSystemPrompt = customSystemPrompt

        Task {
            do {
                let rawTranscript = try await self.transcribeAudioFile(audioURL)
                let parsedTranscript = Self.parseTranscriptCommands(
                    from: rawTranscript,
                    pressEnterCommandEnabled: self.isPressEnterVoiceCommandEnabled
                )

                let finalTranscript: String
                let processingStatus: String
                let postProcessingPrompt: String
                let restoredIntent = SessionIntent.fromPersisted(
                    intent: item.intent,
                    selectedText: item.selectedText
                )
                let result = await self.processTranscript(
                    parsedTranscript.transcript,
                    intent: restoredIntent,
                    context: restoredContext,
                    customVocabulary: capturedCustomVocabulary,
                    wordCorrections: self.wordCorrections,
                    customSystemPrompt: capturedCustomSystemPrompt,
                    customContextPrompt: self.customContextPrompt,
                    outputLanguage: self.outputLanguage,
                    cleanupMode: self.smartCleanupMode,
                    wakeCommandsEnabled: self.wakeCommandsEnabled,
                    plainMegaphoneWakeWordEnabled: self.plainMegaphoneWakeWordEnabled
                )
                finalTranscript = result.finalTranscript
                processingStatus = Self.statusMessage(
                    for: result.outcome,
                    parsedTranscript: parsedTranscript,
                    isRetry: true
                )
                postProcessingPrompt = result.prompt

                await MainActor.run {
                    let updatedItem = PipelineHistoryItem(
                        intent: item.intent,
                        selectedText: item.selectedText,
                        capturedSelection: item.capturedSelection,
                        id: item.id,
                        timestamp: item.timestamp,
                        rawTranscript: parsedTranscript.transcript,
                        postProcessedTranscript: finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines),
                        postProcessingPrompt: postProcessingPrompt,
                        systemPrompt: item.systemPrompt,
                        contextSummary: item.contextSummary,
                        contextSystemPrompt: item.contextSystemPrompt,
                        contextPrompt: item.contextPrompt,
                        contextScreenshotDataURL: item.contextScreenshotDataURL,
                        contextScreenshotStatus: item.contextScreenshotStatus,
                        postProcessingStatus: processingStatus,
                        debugStatus: "Retried",
                        customVocabulary: item.customVocabulary,
                        audioFileName: item.audioFileName,
                        contextAppName: item.contextAppName,
                        contextBundleIdentifier: item.contextBundleIdentifier,
                        contextWindowTitle: item.contextWindowTitle
                    )
                    do {
                        try pipelineHistoryStore.update(updatedItem)
                        pipelineHistory = pipelineHistoryStore.loadAllHistory()
                        let trimmedRetryTranscript = finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedRetryTranscript.isEmpty {
                            lastTranscript = trimmedRetryTranscript
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(trimmedRetryTranscript, forType: .string)
                        }
                    } catch {
                        errorMessage = "Failed to save retry result: \(error.localizedDescription)"
                    }
                    retryingItemIDs.remove(item.id)
                }
            } catch {
                await MainActor.run {
                    let updatedItem = PipelineHistoryItem(
                        intent: item.intent,
                        selectedText: item.selectedText,
                        capturedSelection: item.capturedSelection,
                        id: item.id,
                        timestamp: item.timestamp,
                        rawTranscript: item.rawTranscript,
                        postProcessedTranscript: item.postProcessedTranscript,
                        postProcessingPrompt: item.postProcessingPrompt,
                        systemPrompt: item.systemPrompt,
                        contextSummary: item.contextSummary,
                        contextSystemPrompt: item.contextSystemPrompt,
                        contextPrompt: item.contextPrompt,
                        contextScreenshotDataURL: item.contextScreenshotDataURL,
                        contextScreenshotStatus: item.contextScreenshotStatus,
                        postProcessingStatus: "Error: \(error.localizedDescription)",
                        debugStatus: "Retry failed",
                        customVocabulary: item.customVocabulary,
                        audioFileName: item.audioFileName,
                        contextAppName: item.contextAppName,
                        contextBundleIdentifier: item.contextBundleIdentifier,
                        contextWindowTitle: item.contextWindowTitle
                    )
                    do {
                        try pipelineHistoryStore.update(updatedItem)
                        pipelineHistory = pipelineHistoryStore.loadAllHistory()
                    } catch {}
                    retryingItemIDs.remove(item.id)
                }
            }
        }
    }

    func startAccessibilityPolling() {
        accessibilityTimer?.invalidate()
        accessibilityTimer = nil
        hasAccessibility = AXIsProcessTrusted()
        hasScreenRecordingPermission = hasScreenCapturePermission()
        if hasAccessibility && hasScreenRecordingPermission {
            return
        }
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.hasAccessibility = AXIsProcessTrusted()
                self.hasScreenRecordingPermission = self.hasScreenCapturePermission()
                if self.hasAccessibility && self.hasScreenRecordingPermission {
                    self.accessibilityTimer?.invalidate()
                    self.accessibilityTimer = nil
                }
            }
        }
    }

    func stopAccessibilityPolling() {
        accessibilityTimer?.invalidate()
        accessibilityTimer = nil
    }

    func openAccessibilitySettings() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if !trusted {
            openPrivacySettingsPane("Privacy_Accessibility")
        }
    }

    func openMicrophoneSettings() {
        openPrivacySettingsPane("Privacy_Microphone")
    }

    func requestMicrophoneAccess(completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            refreshAvailableMicrophones()
            DispatchQueue.main.async {
                completion(true)
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.refreshAvailableMicrophones()
                    }
                    completion(granted)
                }
            }
        case .denied, .restricted:
            openMicrophoneSettings()
            DispatchQueue.main.async {
                completion(false)
            }
        @unknown default:
            openMicrophoneSettings()
            DispatchQueue.main.async {
                completion(false)
            }
        }
    }

    func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func requestScreenCapturePermission() {
        // ScreenCaptureKit triggers the "Screen & System Audio Recording"
        // permission dialog on macOS Sequoia+, correctly identifying the
        // running app (unlike the legacy CGWindowListCreateImage path).
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] _, _ in
            DispatchQueue.main.async {
                let granted = CGPreflightScreenCaptureAccess()
                self?.hasScreenRecordingPermission = granted
                if !granted {
                    self?.openScreenCaptureSettings()
                }
            }
        }

        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    }

    func openScreenCaptureSettings() {
        openPrivacySettingsPane("Privacy_ScreenCapture")
    }

    private func openPrivacySettingsPane(_ pane: String) {
        let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
        if let url = settingsURL {
            NSWorkspace.shared.open(url)
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Revert the toggle on failure without re-triggering didSet
            let current = SMAppService.mainApp.status == .enabled
            if current != launchAtLogin {
                launchAtLogin = current
            }
        }
    }

    func refreshLaunchAtLoginStatus() {
        let current = SMAppService.mainApp.status == .enabled
        if current != launchAtLogin {
            launchAtLogin = current
        }
    }

    func refreshAvailableMicrophones() {
        guard !isRecording, !audioRecorder.isRecording else {
            needsMicrophoneRefreshAfterRecording = true
            return
        }

        needsMicrophoneRefreshAfterRecording = false
        availableMicrophones = AudioDevice.availableInputDevices()
    }

    private func refreshAvailableMicrophonesIfNeeded() {
        guard needsMicrophoneRefreshAfterRecording else { return }
        refreshAvailableMicrophones()
    }

    private func installAudioDeviceObservers() {
        removeAudioDeviceObservers()

        let notificationCenter = NotificationCenter.default
        let refreshOnAudioDeviceChange: (Notification) -> Void = { [weak self] notification in
            guard let device = notification.object as? AVCaptureDevice,
                  device.hasMediaType(.audio) else {
                return
            }
            self?.refreshAvailableMicrophones()
        }

        audioDeviceObservers.append(
            notificationCenter.addObserver(
                forName: .AVCaptureDeviceWasConnected,
                object: nil,
                queue: .main,
                using: refreshOnAudioDeviceChange
            )
        )
        audioDeviceObservers.append(
            notificationCenter.addObserver(
                forName: .AVCaptureDeviceWasDisconnected,
                object: nil,
                queue: .main,
                using: refreshOnAudioDeviceChange
            )
        )
    }

    var usesFnShortcut: Bool {
        holdShortcut.usesFnKey || toggleShortcut.usesFnKey || copyAgainShortcut.usesFnKey || cancelShortcut.usesFnKey
    }

    var hasEnabledHoldShortcut: Bool {
        !holdShortcut.isDisabled
    }

    var hasEnabledToggleShortcut: Bool {
        !toggleShortcut.isDisabled
    }

    var shortcutStatusText: String {
        if hotkeyMonitoringErrorMessage != nil {
            return "Global shortcuts unavailable"
        }

        switch (hasEnabledHoldShortcut, hasEnabledToggleShortcut) {
        case (true, true):
            return "Hold \(holdShortcut.displayName) or tap \(toggleShortcut.displayName) to dictate"
        case (true, false):
            return "Hold \(holdShortcut.displayName) to dictate"
        case (false, true):
            return "Tap \(toggleShortcut.displayName) to dictate"
        case (false, false):
            return "No dictation shortcut enabled"
        }
    }

    var shortcutStartDelayMilliseconds: Int {
        Int((shortcutStartDelay * 1000).rounded())
    }

    func savedCustomShortcut(for role: ShortcutRole) -> ShortcutBinding? {
        switch role {
        case .hold:
            return savedHoldCustomShortcut
        case .toggle:
            return savedToggleCustomShortcut
        case .copyAgain:
            return savedCopyAgainCustomShortcut
        case .cancel:
            return savedCancelCustomShortcut
        }
    }

    var commandModeManualModifierValidationMessage: String? {
        guard isCommandModeEnabled, commandModeStyle == .manual else { return nil }
        return commandModeManualModifierCollisionMessage(for: commandModeManualModifier)
    }

    @discardableResult
    func setCommandModeEnabled(_ enabled: Bool) -> String? {
        isCommandModeEnabled = enabled
        if enabled, commandModeStyle == .manual {
            return commandModeManualModifierCollisionMessage(for: commandModeManualModifier)
        }
        return nil
    }

    @discardableResult
    func setCommandModeStyle(_ style: CommandModeStyle) -> String? {
        commandModeStyle = style
        if isCommandModeEnabled, style == .manual {
            return commandModeManualModifierCollisionMessage(for: commandModeManualModifier)
        }
        return nil
    }

    @discardableResult
    func setCommandModeManualModifier(_ modifier: CommandModeManualModifier) -> String? {
        // Match sibling setters: always commit, then validate.
        commandModeManualModifier = modifier
        if isCommandModeEnabled, commandModeStyle == .manual {
            return commandModeManualModifierCollisionMessage(for: modifier)
        }
        return nil
    }

    @discardableResult
    func setShortcut(_ binding: ShortcutBinding, for role: ShortcutRole) -> String? {
        let binding = binding.normalizedForStorageMigration()

        if role == .hold || role == .toggle {
            let otherDictationBinding = role == .hold ? toggleShortcut : holdShortcut
            guard !binding.conflicts(with: otherDictationBinding) else {
                return "Hold and tap shortcuts must be distinct."
            }
        }

        if role == .cancel {
            guard binding.kind == .key else {
                return "Cancel Dictation must use a regular key, optionally with modifiers."
            }
            if binding.conflicts(with: holdShortcut) {
                return "Cancel Dictation cannot share a shortcut with Hold to Talk."
            }
            if binding.conflicts(with: toggleShortcut) {
                return "Cancel Dictation cannot share a shortcut with Tap to Toggle."
            }
        }
        if role != .cancel, role != .copyAgain, binding.conflicts(with: cancelShortcut) {
            return "This shortcut is already used by Cancel Dictation."
        }
        if role != .copyAgain, binding.conflicts(with: copyAgainShortcut) {
            return "This shortcut is already used by Paste Again."
        }
        if role == .copyAgain {
            if binding.conflicts(with: cancelShortcut) {
                return "Paste Again cannot share a shortcut with Cancel Dictation."
            }
            if binding.conflicts(with: holdShortcut) {
                return "Paste Again cannot share a shortcut with Hold to Talk."
            }
            if binding.conflicts(with: toggleShortcut) {
                return "Paste Again cannot share a shortcut with Tap to Toggle."
            }
            if isCommandModeEnabled, commandModeStyle == .manual,
               bindingCollides(binding, with: commandModeManualModifier) {
                return "Paste Again cannot share the Edit Mode modifier."
            }
        }

        switch role {
        case .hold:
            if binding.isCustom {
                savedHoldCustomShortcut = binding
            }
            holdShortcut = binding
        case .toggle:
            if binding.isCustom {
                savedToggleCustomShortcut = binding
            }
            toggleShortcut = binding
        case .copyAgain:
            if binding.isCustom {
                savedCopyAgainCustomShortcut = binding
            }
            copyAgainShortcut = binding
        case .cancel:
            if binding != .defaultCancel {
                savedCancelCustomShortcut = binding
            }
            cancelShortcut = binding
        }

        return nil
    }

    private func commandModeManualModifierCollisionMessage(
        for modifier: CommandModeManualModifier,
        holdBinding: ShortcutBinding? = nil,
        toggleBinding: ShortcutBinding? = nil,
        copyAgainBinding: ShortcutBinding? = nil
    ) -> String? {
        let holdBinding = holdBinding ?? holdShortcut
        let toggleBinding = toggleBinding ?? toggleShortcut
        let copyAgainBinding = copyAgainBinding ?? copyAgainShortcut
        let manualModifier = modifier.shortcutModifier

        if !holdBinding.isDisabled && holdBinding.modifiers.contains(manualModifier) {
            return "That modifier is already part of the hold shortcut."
        }
        if !toggleBinding.isDisabled && toggleBinding.modifiers.contains(manualModifier) {
            return "That modifier is already part of the tap shortcut."
        }
        if !copyAgainBinding.isDisabled && copyAgainBinding.modifiers.contains(manualModifier) {
            return "That modifier is already part of the Paste Again shortcut."
        }
        // Modifier-only bindings carry identity in keyCode, not modifiers.
        if !holdBinding.isDisabled,
           holdBinding.kind == .modifierKey,
           let bindingModifier = ShortcutBinding.modifier(forKeyCode: holdBinding.keyCode),
           bindingModifier == manualModifier {
            return "That modifier is already the hold shortcut."
        }
        if !toggleBinding.isDisabled,
           toggleBinding.kind == .modifierKey,
           let bindingModifier = ShortcutBinding.modifier(forKeyCode: toggleBinding.keyCode),
           bindingModifier == manualModifier {
            return "That modifier is already the tap shortcut."
        }
        if !copyAgainBinding.isDisabled,
           copyAgainBinding.kind == .modifierKey,
           let bindingModifier = ShortcutBinding.modifier(forKeyCode: copyAgainBinding.keyCode),
           bindingModifier == manualModifier {
            return "That modifier is already the Paste Again shortcut."
        }

        return nil
    }

    private func bindingCollides(_ binding: ShortcutBinding, with modifier: CommandModeManualModifier) -> Bool {
        guard !binding.isDisabled else { return false }
        let manualModifier = modifier.shortcutModifier
        if binding.modifiers.contains(manualModifier) { return true }
        if binding.kind == .modifierKey,
           let bindingModifier = ShortcutBinding.modifier(forKeyCode: binding.keyCode),
           bindingModifier == manualModifier {
            return true
        }
        return false
    }

    // MARK: - Excluded Apps

    /// Adds an app to the exclusion list. Returns false when the app is
    /// already excluded or carries no usable bundle identifier.
    @discardableResult
    func excludeApp(bundleIdentifier: String?, name: String?) -> Bool {
        guard let app = ExcludedApp(bundleIdentifier: bundleIdentifier, name: name) else {
            return false
        }
        let updated = ExcludedAppList.inserting(app, into: excludedApps)
        guard updated.count != excludedApps.count else { return false }
        excludedApps = updated
        return true
    }

    func removeExcludedApp(bundleIdentifier: String) {
        excludedApps = ExcludedAppList.removing(bundleIdentifier: bundleIdentifier, from: excludedApps)
    }

    func isAppExcluded(bundleIdentifier: String?) -> Bool {
        ExcludedAppList.contains(excludedApps, bundleIdentifier: bundleIdentifier)
    }

    /// The shortcut gate's question, answered at the moment a key arrives.
    /// With no exclusions configured — the common case — this never touches
    /// NSWorkspace at all.
    private func frontmostAppIgnoresShortcuts() -> Bool {
        guard !excludedApps.isEmpty else { return false }
        // A session that started in another app stays fully controllable after
        // focus moves into an excluded one: the toggle shortcut still stops it
        // and the cancel key still cancels it. Exclusion only prevents starts.
        guard !isRecording, !isTranscribing, shortcutSessionController.activeMode == nil else {
            return false
        }
        return isAppExcluded(bundleIdentifier: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    func startHotkeyMonitoring() {
        shouldMonitorHotkeys = true
        hotkeyManager.onShortcutEvent = { [weak self] event in
            DispatchQueue.main.async {
                self?.handleShortcutEvent(event)
            }
        }
        hotkeyManager.onCancelKeyPressed = { [weak self] in
            self?.handleCancelKeyPress() ?? false
        }
        hotkeyManager.onMouseButtonEvent = { [weak self] isDown in
            self?.handleMouseDictationButtonEvent(isDown: isDown) ?? false
        }
        hotkeyManager.shouldIgnoreShortcuts = { [weak self] in
            self?.frontmostAppIgnoresShortcuts() ?? false
        }
        restartHotkeyMonitoring()
    }

    func stopHotkeyMonitoring() {
        shouldMonitorHotkeys = false
        hotkeyMonitoringErrorMessage = nil
        hotkeyManager.onShortcutEvent = nil
        hotkeyManager.onCancelKeyPressed = nil
        hotkeyManager.onMouseButtonEvent = nil
        hotkeyManager.shouldIgnoreShortcuts = nil
        hotkeyManager.stop()
    }

    func suspendHotkeyMonitoringForShortcutCapture() {
        isCapturingShortcut = true
        restartHotkeyMonitoring()
    }

    func resumeHotkeyMonitoringAfterShortcutCapture() {
        isCapturingShortcut = false
        restartHotkeyMonitoring()
    }

    private var activeShortcutConfiguration: ShortcutConfiguration {
        let permittedAdditionalExactMatchModifiers: ShortcutModifiers
        if isCommandModeEnabled, commandModeStyle == .manual {
            permittedAdditionalExactMatchModifiers = commandModeManualModifier.shortcutModifier
        } else {
            permittedAdditionalExactMatchModifiers = []
        }

        return ShortcutConfiguration(
            hold: holdShortcut,
            toggle: toggleShortcut,
            copyAgain: copyAgainShortcut,
            cancel: cancelShortcut,
            permittedAdditionalExactMatchModifiers: permittedAdditionalExactMatchModifiers
        )
    }

    private func restartHotkeyMonitoring() {
        guard shouldMonitorHotkeys, !isCapturingShortcut, !isAwaitingMicrophonePermission else {
            hotkeyManager.stop()
            return
        }

        do {
            try hotkeyManager.start(
                configuration: activeShortcutConfiguration,
                mouseButtonNumber: isMouseDictationEnabled ? mouseDictationButton : nil
            )
            hotkeyMonitoringErrorMessage = nil
        } catch {
            hotkeyMonitoringErrorMessage = error.localizedDescription
            os_log(.error, log: recordingLog, "Hotkey monitoring failed to start: %{public}@", error.localizedDescription)
        }
    }

    private func handleShortcutEvent(_ event: ShortcutEvent) {
        if event == .copyAgainTriggered {
            copyLastTranscriptToPasteboard()
            return
        }

        guard let action = shortcutSessionController.handle(event: event, isTranscribing: isTranscribing) else {
            return
        }

        switch action {
        case .start(let mode):
            os_log(.info, log: recordingLog, "Shortcut start fired for mode %{public}@", mode.rawValue)
            scheduleShortcutStart(mode: mode)
        case .stop:
            cancelPendingShortcutStart()
            guard isRecording else {
                shortcutSessionController.reset()
                activeRecordingTriggerMode = nil
                return
            }
            stopAndTranscribe()
        case .switchedToToggle:
            if isRecording {
                activeRecordingTriggerMode = .toggle
                overlayManager.setRecordingTriggerMode(.toggle, animated: true)
            } else if pendingShortcutStartMode != nil {
                pendingShortcutStartMode = .toggle
            }
        }
    }

    /// Mouse push-to-talk. Down starts a hold session through the exact same
    /// funnel the keyboard uses (handleShortcutEvent → session controller);
    /// up ends it. Runs synchronously inside the event-tap callback, so the
    /// consume decision is made from cheap state checks and the actual
    /// session work is deferred to the next main-queue turn — mirroring how
    /// keyboard shortcut events are dispatched.
    /// Returns true to swallow the click so it never reaches the target app.
    private func handleMouseDictationButtonEvent(isDown: Bool) -> Bool {
        if isDown {
            // A keyboard-triggered session (or in-flight transcription) wins:
            // let the click through untouched.
            guard shortcutSessionController.activeMode == nil, !isTranscribing else {
                return false
            }
            isMouseHoldSessionActive = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isMouseHoldSessionActive else { return }
                self.handleShortcutEvent(.holdActivated)
                if self.shortcutSessionController.activeMode != .hold {
                    self.isMouseHoldSessionActive = false
                }
            }
            return true
        }

        guard isMouseHoldSessionActive else { return false }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isMouseHoldSessionActive else { return }
            self.isMouseHoldSessionActive = false
            self.handleShortcutEvent(.holdDeactivated)
        }
        return true
    }


    /// Consumes the configured cancel key only while a session it can cancel
    /// is active (transcribing, or a pending/active toggle dictation). In
    /// every other situation this returns false and the key event passes
    /// through to the frontmost app untouched.
    private func handleCancelKeyPress() -> Bool {
        if isTranscribing {
            cancelTranscription()
            return true
        }

        if pendingShortcutStartMode == .toggle || activeRecordingTriggerMode == .toggle {
            cancelToggleShortcutSession()
            return true
        }

        return false
    }

    /// Copies the last transcript to the pasteboard and pastes it into the
    /// focused app — Wispr Flow style. Reuses the dictation paste pipeline so
    /// preserveClipboard is honored and the synthetic Cmd+V waits for the
    /// trigger shortcut to be fully released.
    func copyLastTranscriptToPasteboard() {
        guard !lastTranscript.isEmpty else { return }
        let pendingClipboardRestore = writeTranscriptToPasteboard(lastTranscript)
        pasteAtCursorWhenShortcutReleased { [weak self] in
            self?.restoreClipboardIfNeeded(pendingClipboardRestore)
        }
    }

    /// Whether "Revert Last Cleanup" can do anything: a dictation landed
    /// recently enough to still be replaceable and its literal transcript
    /// actually differs from what the cleanup pasted.
    @MainActor
    var canRevertLastDictationToRaw: Bool {
        guard !isRecording, !isTranscribing else { return false }
        guard let item = recentDictationHistoryItem(in: nil, now: Date()) else { return false }
        return RawRevertEligibility.revertTarget(
            rawTranscript: item.rawTranscript,
            cleanedTranscript: item.postProcessedTranscript
        ) != nil
    }

    /// Wispr Flow-style "AI edit undo": when the smart cleanup over-edited,
    /// recover exactly what was said. If the last cleaned dictation is still
    /// sitting immediately before the caret, select it with the same
    /// accessibility machinery the wake-command REPLACE_PREVIOUS flow uses
    /// and paste the literal (pre-cleanup) transcript over the selection.
    @MainActor
    func revertLastDictationToRaw() {
        guard !isRecording, !isTranscribing else { return }
        let context = fallbackContextAtStop()
        guard let item = recentDictationHistoryItem(in: context, now: Date()),
              let rawTranscript = RawRevertEligibility.revertTarget(
                  rawTranscript: item.rawTranscript,
                  cleanedTranscript: item.postProcessedTranscript
              ) else {
            overlayManager.showError("Nothing to revert: no recent cleaned dictation in this app.")
            return
        }

        let cleanedTarget = item.postProcessedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingClipboardRestore = writeTranscriptToPasteboard(rawTranscript)
        pasteAtCursorWhenShortcutReleased(performPaste: false) { [weak self] in
            guard let self else { return }
            // The reverted text keeps a spoken-prompt flag the paste had;
            // a clipboard left holding it should hold only what was said.
            let spoken = PromptOriginFlag.removingMarkers(from: rawTranscript)
            if pendingClipboardRestore == nil, spoken != rawTranscript {
                self.leaveOnClipboard(spoken, insteadOf: rawTranscript)
            }
            guard self.contextService.selectTextImmediatelyBeforeCaret(matching: cleanedTarget) else {
                // Nothing was selected, so pasting would duplicate text
                // instead of replacing it. Leave the document alone.
                self.restoreClipboardIfNeeded(pendingClipboardRestore)
                self.overlayManager.showError("Couldn't revert: the dictated text is no longer at the cursor.")
                return
            }
            self.pasteAtCursor()
            self.restoreClipboardIfNeeded(pendingClipboardRestore)
            self.recordRawRevert(of: item, rawTranscript: rawTranscript)
        }
    }

    /// After a successful revert the literal transcript is what sits before
    /// the caret, so it becomes the tracked previous text: follow-up wake
    /// commands ("megaphone, make that shorter") must edit the reverted
    /// words, and Paste Again must repeat them.
    @MainActor
    private func recordRawRevert(of item: PipelineHistoryItem, rawTranscript: String) {
        let updatedItem = PipelineHistoryItem(
            intent: item.intent,
            selectedText: item.selectedText,
            capturedSelection: item.capturedSelection,
            id: item.id,
            timestamp: item.timestamp,
            rawTranscript: item.rawTranscript,
            postProcessedTranscript: rawTranscript,
            postProcessingPrompt: item.postProcessingPrompt,
            systemPrompt: item.systemPrompt,
            contextSummary: item.contextSummary,
            contextSystemPrompt: item.contextSystemPrompt,
            contextPrompt: item.contextPrompt,
            contextScreenshotDataURL: item.contextScreenshotDataURL,
            contextScreenshotStatus: item.contextScreenshotStatus,
            postProcessingStatus: item.postProcessingStatus + " — reverted to literal transcript",
            debugStatus: item.debugStatus,
            customVocabulary: item.customVocabulary,
            audioFileName: item.audioFileName,
            contextAppName: item.contextAppName,
            contextBundleIdentifier: item.contextBundleIdentifier,
            contextWindowTitle: item.contextWindowTitle
        )
        do {
            try pipelineHistoryStore.update(updatedItem)
            pipelineHistory = pipelineHistoryStore.loadAllHistory()
        } catch {
            errorMessage = "Unable to save revert in run history: \(error.localizedDescription)"
        }
        lastTranscript = PromptOriginFlag.removingMarkers(from: rawTranscript)
        statusText = "Reverted to literal transcript"
        scheduleReadyStatusReset(after: 3, matching: ["Reverted to literal transcript"])
    }

    func toggleRecording() {
        os_log(.info, log: recordingLog, "toggleRecording() called, isRecording=%{public}d", isRecording)
        cancelPendingShortcutStart()
        if isRecording {
            stopAndTranscribe()
        } else {
            shortcutSessionController.beginManual(mode: .toggle)
            startRecording(triggerMode: .toggle)
        }
    }

    private func handleOverlayStopButtonPressed() {
        guard isRecording, activeRecordingTriggerMode == .toggle else { return }
        stopAndTranscribe()
    }

    private func cancelToggleShortcutSession() {
        guard pendingShortcutStartMode == .toggle || activeRecordingTriggerMode == .toggle else { return }

        cancelPendingShortcutStart()
        shortcutSessionController.reset()
        isMouseHoldSessionActive = false
        activeRecordingTriggerMode = nil
        audioRecorder.onRecordingReady = nil
        audioRecorder.onRecordingFailure = nil
        audioLevelCancellable?.cancel()
        audioLevelCancellable = nil
        cancelRecordingInitializationTimer()
        contextCaptureTask?.cancel()
        contextCaptureTask = nil
        capturedContext = nil
        currentSessionIntent = .dictation
        isRecording = false
        errorMessage = nil
        debugStatusMessage = "Cancelled"
        statusText = "Cancelled"
        overlayManager.dismiss()
        tearDownNativeStreamingSession()
        audioRecorder.cancelRecording()
        restoreAudioInterruptionIfNeeded()
        endCriticalDictationActivity()
        refreshAvailableMicrophonesIfNeeded()
        if !isRecording && !isTranscribing && statusText == "Cancelled" {
            scheduleReadyStatusReset(after: 2, matching: ["Cancelled"])
        }
    }

    private func cancelTranscription() {
        guard isTranscribing else { return }

        transcriptionTask?.cancel()
        transcriptionTask = nil
        contextCaptureTask?.cancel()
        contextCaptureTask = nil
        capturedContext = nil
        shortcutSessionController.reset()
        activeRecordingTriggerMode = nil
        currentSessionIntent = .dictation
        isRecording = false
        isTranscribing = false
        errorMessage = nil
        debugStatusMessage = "Cancelled"
        statusText = "Cancelled"
        overlayManager.dismiss()
        audioRecorder.cleanup()
        if let transcribingAudioFileName {
            Self.deleteAudioFile(transcribingAudioFileName)
            self.transcribingAudioFileName = nil
        }
        endCriticalDictationActivity()
        refreshAvailableMicrophonesIfNeeded()
        if !isRecording && !isTranscribing && statusText == "Cancelled" {
            scheduleReadyStatusReset(after: 2, matching: ["Cancelled"])
        }
    }

    private func scheduleShortcutStart(mode: RecordingTriggerMode) {
        cancelPendingShortcutStart(resetMode: false)
        pendingSelectionSnapshot = contextService.collectSelectionSnapshot()
        pendingManualCommandInvocation = hotkeyManager.currentPressedModifiers.contains(
            commandModeManualModifier.shortcutModifier
        )
        pendingShortcutStartMode = mode
        let delay = shortcutStartDelay

        guard delay > 0 else {
            pendingShortcutStartMode = nil
            startRecording(triggerMode: mode)
            return
        }

        pendingShortcutStartTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }

            await MainActor.run { [weak self] in
                guard let self, let pendingMode = self.pendingShortcutStartMode else { return }
                self.pendingShortcutStartTask = nil
                self.pendingShortcutStartMode = nil
                self.startRecording(triggerMode: pendingMode)
            }
        }
    }

    private func cancelPendingShortcutStart(resetMode: Bool = true) {
        pendingShortcutStartTask?.cancel()
        pendingShortcutStartTask = nil
        pendingSelectionSnapshot = nil
        pendingManualCommandInvocation = false
        if resetMode {
            pendingShortcutStartMode = nil
        }
    }

    private func resolveSessionIntent(
        triggerMode: RecordingTriggerMode,
        selectionSnapshot: AppSelectionSnapshot,
        manualCommandRequested: Bool
    ) -> SessionIntent? {
        guard isCommandModeEnabled else {
            return .dictation
        }

        let automatic = commandModeStyle == .automatic
        if !automatic {
            // If the binding IS the manual modifier, the "modifier pressed"
            // signal is the binding's own press. Fall back to plain dictation.
            let activeBinding: ShortcutBinding = (triggerMode == .toggle) ? toggleShortcut : holdShortcut
            if activeBinding.kind == .modifierKey,
               let bindingModifier = ShortcutBinding.modifier(forKeyCode: activeBinding.keyCode),
               bindingModifier == commandModeManualModifier.shortcutModifier {
                return .dictation
            }
            if let message = commandModeManualModifierCollisionMessage(for: commandModeManualModifier) {
                rejectInvalidCommandModeModifier(triggerMode: triggerMode, message: message)
                return nil
            }
        }
        let invocation: CommandInvocation = automatic ? .automatic : .manual
        func decide(_ snapshot: AppSelectionSnapshot) -> EditSelectionDecision {
            EditSelectionDecision.decide(
                automatic: automatic,
                manualRequested: manualCommandRequested,
                selectedText: snapshot.selectedText,
                selectionKnown: snapshot.complete
            )
        }
        var decision = decide(selectionSnapshot)
        if decision == .unknown {
            // The app was slow to answer: ask once more, with more time,
            // before deciding anything.
            decision = decide(contextService.collectSelectionSnapshot(retry: true))
        }
        switch decision {
        case .dictation:
            return .dictation
        case .command(let selectedText):
            return .command(invocation: invocation, selectedText: selectedText)
        case .needsSelection:
            rejectCommandModeSelectionRequirement(triggerMode: triggerMode)
            return nil
        case .unknown:
            // Never reject or downgrade on "unknown": record now, and decide
            // from the session's own capture, which has more time.
            return .selectionPending(invocation: invocation)
        }
    }

    private func rejectCommandModeSelectionRequirement(triggerMode: RecordingTriggerMode) {
        currentSessionIntent = .dictation
        activeRecordingTriggerMode = nil
        pendingSelectionSnapshot = nil
        pendingManualCommandInvocation = false
        errorMessage = "Select text to transform first."
        statusText = "Select text to transform first"
        debugStatusMessage = "Edit mode requires selected text"
        shortcutSessionController.reset()
        if triggerMode == .toggle {
            cancelPendingShortcutStart()
        }
        playErrorSound()
        scheduleReadyStatusReset(after: 2, matching: ["Select text to transform first"])
    }

    private func rejectInvalidCommandModeModifier(triggerMode: RecordingTriggerMode, message: String) {
        currentSessionIntent = .dictation
        activeRecordingTriggerMode = nil
        pendingSelectionSnapshot = nil
        pendingManualCommandInvocation = false
        errorMessage = message
        statusText = "Fix Edit Mode modifier"
        debugStatusMessage = "Edit mode modifier conflicts with dictation shortcuts"
        shortcutSessionController.reset()
        if triggerMode == .toggle {
            cancelPendingShortcutStart()
        }
        playErrorSound()
        scheduleReadyStatusReset(after: 2, matching: ["Fix Edit Mode modifier"])
    }

    private func startRecording(triggerMode: RecordingTriggerMode) {
        let t0 = CFAbsoluteTimeGetCurrent()
        os_log(.info, log: recordingLog, "startRecording() entered")
        guard !isRecording && !isTranscribing else { return }
        let scheduledSelectionSnapshot = pendingSelectionSnapshot
        let scheduledManualCommandInvocation = pendingManualCommandInvocation
        cancelPendingShortcutStart()
        guard prepareRecordingStart(
            triggerMode: triggerMode,
            selectionSnapshot: scheduledSelectionSnapshot,
            manualCommandRequested: scheduledSelectionSnapshot == nil
                ? hotkeyManager.currentPressedModifiers.contains(commandModeManualModifier.shortcutModifier)
                : scheduledManualCommandInvocation,
            startedAt: t0
        ) else { return }
        guard ensureMicrophoneAccess() else { return }
        os_log(.info, log: recordingLog, "mic access check passed: %.3fms", (CFAbsoluteTimeGetCurrent() - t0) * 1000)
        applyAudioInterruptionIfNeeded()
        beginRecording(triggerMode: triggerMode)
        os_log(.info, log: recordingLog, "startRecording() finished: %.3fms", (CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    private func prepareRecordingStart(
        triggerMode: RecordingTriggerMode,
        selectionSnapshot: AppSelectionSnapshot? = nil,
        manualCommandRequested: Bool? = nil,
        startedAt: CFAbsoluteTime? = nil
    ) -> Bool {
        activeRecordingTriggerMode = triggerMode
        let isAccessibilityTrusted = AXIsProcessTrusted()
        hasAccessibility = isAccessibilityTrusted
        guard isAccessibilityTrusted else {
            errorMessage = "Accessibility permission required. Grant access in System Settings > Privacy & Security > Accessibility."
            statusText = "No Accessibility"
            activeRecordingTriggerMode = nil
            currentSessionIntent = .dictation
            shortcutSessionController.reset()
            showAccessibilityAlert()
            return false
        }
        if let startedAt {
            os_log(.info, log: recordingLog, "accessibility check passed: %.3fms", (CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        }

        let selectionSnapshot = selectionSnapshot ?? contextService.collectSelectionSnapshot()
        let manualCommandRequested = manualCommandRequested
            ?? hotkeyManager.currentPressedModifiers.contains(commandModeManualModifier.shortcutModifier)
        guard let resolvedIntent = resolveSessionIntent(
            triggerMode: triggerMode,
            selectionSnapshot: selectionSnapshot,
            manualCommandRequested: manualCommandRequested
        ) else { return false }

        hasScreenRecordingPermission = hasScreenCapturePermission()

        currentSessionIntent = resolvedIntent
        overlayManager.setRecordingTriggerMode(triggerMode, animated: false)
        return true
    }

    private func ensureMicrophoneAccess() -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            guard let triggerMode = activeRecordingTriggerMode else {
                return false
            }

            prepareForMicrophonePermissionPrompt(
                triggerMode: triggerMode,
                selectionSnapshot: pendingSelectionSnapshot ?? contextService.collectSelectionSnapshot(),
                manualCommandRequested: currentSessionIntent.isManualCommand
            )
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let strongSelf = self else { return }
                    let pendingTriggerMode = strongSelf.pendingMicrophonePermissionTriggerMode
                    let pendingSelectionSnapshot = strongSelf.pendingMicrophonePermissionSelectionSnapshot
                    let pendingManualCommandRequested = strongSelf.pendingMicrophonePermissionManualCommandRequested
                    strongSelf.pendingMicrophonePermissionTriggerMode = nil
                    strongSelf.pendingMicrophonePermissionSelectionSnapshot = nil
                    strongSelf.pendingMicrophonePermissionManualCommandRequested = nil
                    strongSelf.isAwaitingMicrophonePermission = false
                    strongSelf.restartHotkeyMonitoring()

                    guard let triggerMode = pendingTriggerMode else { return }
                    if granted {
                        strongSelf.errorMessage = nil
                        if triggerMode == .toggle {
                            guard strongSelf.prepareRecordingStart(
                                triggerMode: .toggle,
                                selectionSnapshot: pendingSelectionSnapshot,
                                manualCommandRequested: pendingManualCommandRequested
                            ) else { return }
                            strongSelf.shortcutSessionController.beginManual(mode: .toggle)
                            strongSelf.applyAudioInterruptionIfNeeded()
                            strongSelf.beginRecording(triggerMode: .toggle)
                        } else {
                            strongSelf.currentSessionIntent = .dictation
                            strongSelf.statusText = "Microphone access granted. Press and hold again to record."
                            strongSelf.scheduleReadyStatusReset(
                                after: 2,
                                matching: ["Microphone access granted. Press and hold again to record."]
                            )
                        }
                    } else {
                        strongSelf.errorMessage = "Microphone permission denied. Grant access in System Settings > Privacy & Security > Microphone."
                        strongSelf.statusText = "No Microphone"
                        strongSelf.activeRecordingTriggerMode = nil
                        strongSelf.currentSessionIntent = .dictation
                        strongSelf.shortcutSessionController.reset()
                        strongSelf.showMicrophonePermissionAlert()
                    }
                }
            }
            return false
        default:
            errorMessage = "Microphone permission denied. Grant access in System Settings > Privacy & Security > Microphone."
            statusText = "No Microphone"
            activeRecordingTriggerMode = nil
            currentSessionIntent = .dictation
            shortcutSessionController.reset()
            showMicrophonePermissionAlert()
            return false
        }
    }

    private func prepareForMicrophonePermissionPrompt(
        triggerMode: RecordingTriggerMode,
        selectionSnapshot: AppSelectionSnapshot?,
        manualCommandRequested: Bool?
    ) {
        isAwaitingMicrophonePermission = true
        pendingMicrophonePermissionTriggerMode = triggerMode
        pendingMicrophonePermissionSelectionSnapshot = selectionSnapshot
        pendingMicrophonePermissionManualCommandRequested = manualCommandRequested
        hotkeyManager.stop()
        shortcutSessionController.reset()
        isMouseHoldSessionActive = false
        activeRecordingTriggerMode = nil
        cancelRecordingInitializationTimer()
        audioRecorder.onRecordingReady = nil
        audioRecorder.onRecordingFailure = nil
        audioLevelCancellable?.cancel()
        audioLevelCancellable = nil
        overlayManager.dismiss()
    }

    private func applyAudioInterruptionIfNeeded() {
        guard dictationAudioInterruptionEnabled, activeAudioInterruption == nil else { return }

        let wasMuted = SystemAudioStatus.isDefaultOutputMuted()
        if wasMuted {
            activeAudioInterruption = .muted(previouslyMuted: true)
        } else if SystemAudioStatus.setDefaultOutputMuted(true) {
            activeAudioInterruption = .muted(previouslyMuted: false)
        }
    }

    private func restoreAudioInterruptionIfNeeded() {
        guard let activeAudioInterruption else { return }
        self.activeAudioInterruption = nil

        switch activeAudioInterruption {
        case .muted(let previouslyMuted):
            if !previouslyMuted {
                _ = SystemAudioStatus.setDefaultOutputMuted(false)
            }
        }
    }

    private func beginCriticalDictationActivity() {
        guard !automaticTerminationDisabled else { return }
        ProcessInfo.processInfo.disableAutomaticTermination("Megaphone dictation in progress")
        automaticTerminationDisabled = true
    }

    private func endCriticalDictationActivity() {
        guard automaticTerminationDisabled else { return }
        ProcessInfo.processInfo.enableAutomaticTermination("Megaphone dictation in progress")
        automaticTerminationDisabled = false
    }

    private func beginRecording(triggerMode: RecordingTriggerMode) {
        os_log(.info, log: recordingLog, "beginRecording() entered")
        beginCriticalDictationActivity()
        clearPendingOverlayDismissToken()
        errorMessage = nil

        isRecording = true
        statusText = "Starting..."

        // Show initializing dots only if engine takes longer than 0.2s to start
        var overlayShown = false
        cancelRecordingInitializationTimer()
        let initTimer = DispatchSource.makeTimerSource(queue: .main)
        recordingInitializationTimer = initTimer
        initTimer.schedule(deadline: .now() + 0.2)
        initTimer.setEventHandler { [weak self] in
            guard let self, !overlayShown else { return }
            overlayShown = true
            os_log(.info, log: recordingLog, "engine slow — showing initializing overlay")
            self.clearPendingOverlayDismissToken()
            self.overlayManager.showInitializing(
                mode: self.activeRecordingTriggerMode ?? triggerMode,
                isCommandMode: self.currentSessionIntent.isCommandMode
            )
        }
        initTimer.resume()

        // Transition to waveform when first real audio arrives (any non-zero RMS)
        let deviceUID = selectedMicrophoneID
        audioRecorder.onRecordingReady = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.cancelRecordingInitializationTimer()
                os_log(.info, log: recordingLog, "first real audio — transitioning to waveform")
                self.statusText = "Recording..."
                self.clearPendingOverlayDismissToken()
                if overlayShown {
                    self.overlayManager.transitionToRecording(
                        mode: self.activeRecordingTriggerMode ?? triggerMode,
                        isCommandMode: self.currentSessionIntent.isCommandMode
                    )
                } else {
                    self.overlayManager.showRecording(
                        mode: self.activeRecordingTriggerMode ?? triggerMode,
                        isCommandMode: self.currentSessionIntent.isCommandMode
                    )
                }
                overlayShown = true
                self.playStartSound()
            }
        }
        audioRecorder.onRecordingFailure = { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.cancelRecordingInitializationTimer()
                self.handleRecordingFailure(error)
            }
        }

        startNativeStreamingSession()
        let cleanupSessionID = UUID()
        smartCleanupSessionID = cleanupSessionID
        if smartCleanupMode == .smart || currentSessionIntent.isCommandMode {
            Task {
                await AppleFoundationModelsPostProcessor.shared.prepare(
                    sessionID: cleanupSessionID,
                    editMode: currentSessionIntent.isCommandMode
                )
            }
        }

        // Start engine on background thread so UI isn't blocked
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let t0 = CFAbsoluteTimeGetCurrent()
            do {
                try self.audioRecorder.startRecording(deviceUID: deviceUID)
                os_log(.info, log: recordingLog, "audioRecorder.startRecording() done: %.3fms", (CFAbsoluteTimeGetCurrent() - t0) * 1000)
                DispatchQueue.main.async {
                    guard self.isRecording, self.activeRecordingTriggerMode != nil else { return }
                    self.startContextCapture()
                    self.audioLevelCancellable = self.audioRecorder.$audioLevel
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] level in
                            self?.overlayManager.updateAudioLevel(level)
                        }
                }
            } catch {
                DispatchQueue.main.async {
                    self.cancelRecordingInitializationTimer()
                    guard self.isRecording || self.activeRecordingTriggerMode != nil else { return }
                    self.handleRecordingFailure(error)
                }
            }
        }
    }

    private func handleRecordingFailure(_ error: Error) {
        cancelRecordingInitializationTimer()
        audioRecorder.onRecordingReady = nil
        audioRecorder.onRecordingFailure = nil
        audioLevelCancellable?.cancel()
        audioLevelCancellable = nil
        contextCaptureTask?.cancel()
        contextCaptureTask = nil
        capturedContext = nil
        tearDownNativeStreamingSession()
        audioRecorder.cleanup()
        restoreAudioInterruptionIfNeeded()
        isRecording = false
        isTranscribing = false
        transcriptionTask?.cancel()
        transcriptionTask = nil
        if let transcribingAudioFileName {
            Self.deleteAudioFile(transcribingAudioFileName)
            self.transcribingAudioFileName = nil
        }
        activeRecordingTriggerMode = nil
        currentSessionIntent = .dictation
        shortcutSessionController.reset()
        endCriticalDictationActivity()
        errorMessage = formattedRecordingStartError(error)
        statusText = "Error"
        overlayManager.dismiss()
        refreshAvailableMicrophonesIfNeeded()
    }

    private func formattedRecordingStartError(_ error: Error) -> String {
        if let recorderError = error as? AudioRecorderError {
            return "Failed to start recording: \(recorderError.localizedDescription)"
        }

        let lower = error.localizedDescription.lowercased()
        if lower.contains("operation couldn't be completed") || lower.contains("operation could not be completed") {
            return "Failed to start recording: Audio input error. Verify microphone access is granted and a working mic is selected in System Settings > Sound > Input."
        }

        let nsError = error as NSError
        if nsError.domain == NSOSStatusErrorDomain {
            return "Failed to start recording (audio subsystem error \(nsError.code)). Check microphone permissions and selected input device."
        }

        return "Failed to start recording: \(error.localizedDescription)"
    }

    /// Turn a transcription failure into a concise, user-facing message,
    /// classifying by the locale-independent `URLError.Code` rather than the
    /// system's English description (which varies across releases and locales).
    private func formattedTranscriptionError(_ error: Error) -> String {
        if let code = Self.urlErrorCode(in: error) {
            switch code {
            case .notConnectedToInternet, .networkConnectionLost,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "No internet — check connection"
            case .timedOut:
                return NetworkMonitor.shared.isOnline
                    ? "Request timed out — try again"
                    : "No internet — check connection"
            default:
                break
            }
        }

        let lower = error.localizedDescription.lowercased()
        if lower.contains("timed out") || lower.contains("timeout") {
            return NetworkMonitor.shared.isOnline
                ? "Request timed out — try again"
                : "No internet — check connection"
        }
        if lower.contains("offline") || lower.contains("internet connection")
            || lower.contains("not connected") || lower.contains("network")
            || lower.contains("cannot find host") {
            return "No internet — check connection"
        }
        return error.localizedDescription
    }

    /// Find a `URLError.Code` anywhere in the error's underlying-error chain,
    /// so a wrapped transport error is still classified by its root cause.
    private static func urlErrorCode(in error: Error) -> URLError.Code? {
        var current: Error? = error
        var depth = 0
        while let err = current, depth < 8 {
            if let urlError = err as? URLError {
                return urlError.code
            }
            let nsError = err as NSError
            if nsError.domain == NSURLErrorDomain {
                return URLError.Code(rawValue: nsError.code)
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? Error
            depth += 1
        }
        return nil
    }

    func showMicrophonePermissionAlert() {
        let alert = NSAlert()
        alert.messageText = "Microphone Permission Required"
        alert.informativeText = "\(AppName.displayName) cannot record audio without Microphone access.\n\nGo to System Settings > Privacy & Security > Microphone and enable \(AppName.displayName)."
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Dismiss")
        alert.icon = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openMicrophoneSettings()
        }
    }

    func showAccessibilityAlert() {
        let alert = NSAlert()
        alert.messageText = "Accessibility Permission Required"
        alert.informativeText = "\(AppName.displayName) cannot type transcriptions without Accessibility access.\n\nGo to System Settings > Privacy & Security > Accessibility and enable \(AppName.displayName)."
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Dismiss")
        alert.icon = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openAccessibilitySettings()
        }
    }

    private func precomputeMacros() {
        precomputedMacros = voiceMacros.map { macro in
            PrecomputedMacro(
                original: macro,
                normalizedCommand: normalize(macro.command)
            )
        }
    }

    private func normalize(_ text: String) -> String {
        let lowercased = text.lowercased()
        let strippedPunctuation = lowercased.components(separatedBy: CharacterSet.punctuationCharacters).joined()
        return strippedPunctuation.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseTranscriptCommands(
        from transcript: String,
        pressEnterCommandEnabled: Bool
    ) -> TranscriptCommandParsingResult {
        guard pressEnterCommandEnabled else {
            return TranscriptCommandParsingResult(
                transcript: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
                shouldPressEnterAfterPaste: false
            )
        }

        let fullRange = NSRange(transcript.startIndex..<transcript.endIndex, in: transcript)
        guard
            let match = trailingPressEnterCommandPattern.firstMatch(in: transcript, range: fullRange),
            let commandRange = Range(match.range, in: transcript)
        else {
            return TranscriptCommandParsingResult(
                transcript: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
                shouldPressEnterAfterPaste: false
            )
        }

        var strippedTranscript = transcript
        strippedTranscript.removeSubrange(commandRange)

        return TranscriptCommandParsingResult(
            transcript: strippedTranscript.trimmingCharacters(in: .whitespacesAndNewlines),
            shouldPressEnterAfterPaste: true
        )
    }

    private static func statusMessage(
        for outcome: TranscriptProcessingOutcome,
        parsedTranscript: TranscriptCommandParsingResult,
        isRetry: Bool = false
    ) -> String {
        let status = outcome.statusMessage(isRetry: isRetry)
        guard parsedTranscript.shouldPressEnterAfterPaste else { return status }
        return "\(status); detected press enter command"
    }

    func playAlertSound(named name: String) {
        guard alertSoundsEnabled else { return }

        let sound = NSSound(named: name)
        sound?.volume = soundVolume
        sound?.play()
    }

    func playStartSound() { playAlertSound(named: startSoundName) }
    func playStopSound() { playAlertSound(named: stopSoundName) }
    func playErrorSound() { playAlertSound(named: errorSoundName) }

    private func findMatchingMacro(for transcript: String) -> VoiceMacro? {
        let normalizedTranscript = normalize(transcript)
        guard !normalizedTranscript.isEmpty else { return nil }

        return precomputedMacros.first {
            normalizedTranscript == $0.normalizedCommand
        }?.original
    }

    private enum TranscriptProcessingOutcome {
        case skippedEmptyRawTranscript
        case voiceMacro(command: String)
        case deterministicCleanup
        case smartCleanupSucceeded(elapsed: TimeInterval)
        case smartCleanupFallback(reason: String)
        case smartCleanupSkipped(SmartCleanupBudget.SkipReason)
        case smartCleanupStreamed(StreamedCleanupSummary)
        case preservedExactWording
        case commandModeSucceeded(invocation: CommandInvocation)
        case commandModeFailedFallback(invocation: CommandInvocation)
        case wakeCommandSucceeded(phrase: WakePhrase, elapsed: TimeInterval)
        case wakeCommandFailedFallback(phrase: WakePhrase, reason: String)
        case transformApplied(name: String, elapsed: TimeInterval)

        func statusMessage(isRetry: Bool = false) -> String {
            switch self {
            case .skippedEmptyRawTranscript:
                return "Skipped macros and post-processing for empty raw transcript"
            case .voiceMacro(let command):
                return "Voice macro used: \(command)"
            case .deterministicCleanup:
                return "Basic on-device cleanup used"
            case .smartCleanupSucceeded(let elapsed):
                let timing = String(format: "%.2fs", elapsed)
                return isRetry ? "Smart on-device cleanup succeeded (retried, \(timing))" : "Smart on-device cleanup succeeded (\(timing))"
            case .smartCleanupFallback(let reason):
                return "Smart cleanup unavailable; basic cleanup used (\(reason))"
            case .smartCleanupSkipped(.tooLongToFinishInTime):
                return "Basic cleanup used: too long for Smart cleanup to finish without a wait"
            case .smartCleanupSkipped(.modelIsNotKeepingUp):
                return "Basic cleanup used: Smart cleanup is running slowly right now"
            case .smartCleanupStreamed(let summary):
                return summary.statusMessage
            case .preservedExactWording:
                return "Preserved exact wording, skipped post-processing"
            case .commandModeSucceeded(let invocation):
                return "Edit mode succeeded (\(invocation.rawValue))"
            case .commandModeFailedFallback(let invocation):
                return "Edit mode failed, using selected text (\(invocation.rawValue))"
            case .wakeCommandSucceeded(let phrase, let elapsed):
                return "\(phrase.displayName) command succeeded (\(String(format: "%.2fs", elapsed)))"
            case .wakeCommandFailedFallback(let phrase, let reason):
                return "\(phrase.displayName) command unavailable; pasted request (\(reason))"
            case .transformApplied(let name, let elapsed):
                return "Transform “\(name)” applied (\(String(format: "%.2fs", elapsed)))"
            }
        }
    }

    /// The newest pipeline-history entry whose inserted text is recent
    /// enough (`wakeCommandPreviousTextWindow`) to still count as "the
    /// previous dictation". Pass a context to additionally require that the
    /// entry was dictated into the same app and window; pass nil when the
    /// destination cannot be known yet (e.g. menu item validation).
    @MainActor
    private func recentDictationHistoryItem(in context: AppContext?, now: Date) -> PipelineHistoryItem? {
        pipelineHistory.first { item in
            let text = item.postProcessedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return false }
            if let invalidatedAt = previousDictationInvalidatedAt, item.timestamp <= invalidatedAt {
                return false
            }
            let age = now.timeIntervalSince(item.timestamp)
            guard age >= 0, age <= wakeCommandPreviousTextWindow else { return false }
            guard let context else { return true }

            let previousBundleID = item.contextBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
            let currentBundleID = context.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let previousBundleID, !previousBundleID.isEmpty,
               let currentBundleID, !currentBundleID.isEmpty,
               previousBundleID != currentBundleID {
                return false
            }

            let previousWindowTitle = item.contextWindowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let currentWindowTitle = context.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let previousWindowTitle, !previousWindowTitle.isEmpty,
               let currentWindowTitle, !currentWindowTitle.isEmpty,
               previousWindowTitle.caseInsensitiveCompare(currentWindowTitle) != .orderedSame {
                return false
            }
            return true
        }
    }

    @MainActor
    private func recentTextForWakeCommand(in context: AppContext, now: Date) -> String? {
        recentDictationHistoryItem(in: context, now: now)?.postProcessedTranscript
    }

    private func processTranscript(
        _ rawTranscript: String,
        intent: SessionIntent,
        context: AppContext,
        customVocabulary: String,
        wordCorrections: String,
        customSystemPrompt: String,
        customContextPrompt: String,
        outputLanguage: String = "",
        cleanupMode: SmartCleanupMode,
        wakeCommandsEnabled: Bool,
        plainMegaphoneWakeWordEnabled: Bool,
        previousText: String? = nil,
        smartSessionID: UUID? = nil,
        streamedCleanup: StreamingSmartCleanup? = nil
    ) async -> (
        finalTranscript: String,
        outcome: TranscriptProcessingOutcome,
        prompt: String,
        replacementTarget: String?
    ) {
        let trimmedRawTranscript = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedRawTranscript.isEmpty else {
            return ("", .skippedEmptyRawTranscript, "", nil)
        }

        let settings = cleanupSettings(
            for: context,
            customVocabulary: customVocabulary,
            wordCorrections: wordCorrections,
            customSystemPrompt: customSystemPrompt,
            customContextPrompt: customContextPrompt,
            outputLanguage: outputLanguage
        )
        let vocabulary = settings.vocabulary
        let formality = settings.formality

        if wakeCommandsEnabled, case .dictation = intent, let wake = WakePhraseMatcher.detect(
            in: trimmedRawTranscript,
            plainMegaphoneEnabled: plainMegaphoneWakeWordEnabled
        ) {
            let command = wake.trailingText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else {
                return ("", .wakeCommandFailedFallback(phrase: wake.phrase, reason: "empty request"), "", nil)
            }
            // Transform invocations ("polish that") are matched
            // deterministically and never routed through the command model:
            // the named directive is applied to the recent dictation and the
            // result replaces it, exactly like REPLACE_PREVIOUS.
            if let transform = TransformStore.match(command: command, in: transforms) {
                guard let previousText, !previousText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return (
                        "",
                        .wakeCommandFailedFallback(phrase: wake.phrase, reason: "no recent dictation to transform"),
                        "",
                        nil
                    )
                }
                do {
                    let result = try await AppleFoundationModelsPostProcessor.shared.applyTransform(
                        instruction: transform.instruction,
                        to: PromptOriginFlag.removingMarkers(from: previousText),
                        vocabulary: vocabulary,
                        timeout: 5
                    )
                    return (
                        result.text,
                        .transformApplied(name: transform.name, elapsed: result.elapsed),
                        result.prompt,
                        previousText
                    )
                } catch {
                    os_log(.error, log: recordingLog, "Transform failed: %{public}@", error.localizedDescription)
                    return (
                        command,
                        .wakeCommandFailedFallback(phrase: wake.phrase, reason: error.localizedDescription),
                        "",
                        nil
                    )
                }
            }
            // Read the visible window text on-device so requests that point
            // at on-screen content ("reply to this email") have their source.
            let screenText: String?
            if OnScreenContext.isEnabled() {
                screenText = await ScreenTextService.shared.visibleText()
            } else {
                screenText = nil
            }
            do {
                let result = try await AppleFoundationModelsPostProcessor.shared.executeCommand(
                    command,
                    appName: context.appName,
                    bundleIdentifier: context.bundleIdentifier,
                    windowTitle: context.windowTitle,
                    contextSummary: context.contextSummary,
                    selectedText: context.selectedText,
                    previousText: previousText.map(PromptOriginFlag.removingMarkers),
                    screenText: screenText,
                    vocabulary: vocabulary,
                    formality: formality,
                    timeout: 5
                )
                return (
                    result.text,
                    .wakeCommandSucceeded(phrase: wake.phrase, elapsed: result.elapsed),
                    result.prompt,
                    result.replacesPreviousText ? previousText : nil
                )
            } catch {
                os_log(.error, log: recordingLog, "Wake command failed: %{public}@", error.localizedDescription)
                return (
                    command,
                    .wakeCommandFailedFallback(phrase: wake.phrase, reason: error.localizedDescription),
                    "",
                    nil
                )
            }
        }

        if case .command(let invocation, let selectedText) = intent {
            do {
                let result = try await AppleFoundationModelsPostProcessor.shared.transformSelection(
                    selectedText: selectedText,
                    command: rawTranscript,
                    appName: context.appName,
                    bundleIdentifier: context.bundleIdentifier,
                    windowTitle: context.windowTitle,
                    vocabulary: vocabulary,
                    formality: formality,
                    sessionID: smartSessionID,
                    timeout: 4
                )
                return (result.text, .commandModeSucceeded(invocation: invocation), result.prompt, nil)
            } catch {
                os_log(.error, log: recordingLog, "Edit mode failed: %{public}@", error.localizedDescription)
                return (selectedText, .commandModeFailedFallback(invocation: invocation), "", nil)
            }
        }

        if let macro = findMatchingMacro(for: trimmedRawTranscript) {
            os_log(.info, log: recordingLog, "Voice macro triggered: %{public}@", macro.command)
            return (macro.payload, .voiceMacro(command: macro.command), "", nil)
        }

        // Exact means exact: only the replacements the user wrote themselves.
        if cleanupMode == .exact {
            let exact = TranscriptTidier.apply(
                corrections: settings.corrections,
                to: settings.restrainingPausePunctuation(trimmedRawTranscript)
            )
            return (exact, .preservedExactWording, "", nil)
        }

        // Plain dictation from here on: wake commands, edits and macros have
        // returned. Parts already cleaned while the user spoke are joined to
        // a cleaned tail; when that is not safe, the single-shot path runs.
        if cleanupMode == .smart, let streamedCleanup, let joined = await joinStreamedCleanup(
            streamedCleanup,
            transcript: trimmedRawTranscript,
            context: context,
            settings: settings,
            smartSessionID: smartSessionID
        ) {
            return joined
        }

        let safeFallback = await basicCleanup(trimmedRawTranscript, settings: settings, context: context)
        if cleanupMode == .basic {
            return (safeFallback, .deterministicCleanup, "", nil)
        }

        // The model gets the same tidied text, so fillers are gone whatever
        // it does; validation compares its output against this text.
        switch await AppleFoundationModelsPostProcessor.shared.attemptCleanup(
            safeFallback,
            context: context,
            settings: settings,
            textBeforeCaret: context.textBeforeCaret,
            sessionID: smartSessionID
        ) {
        case .cleaned(let text, let prompt, let elapsed):
            return (settings.enforcingPreferences(on: text), .smartCleanupSucceeded(elapsed: elapsed), prompt, nil)
        case .skipped(let reason):
            return (safeFallback, .smartCleanupSkipped(reason), "", nil)
        case .failed(let reason, _):
            os_log(.error, log: recordingLog, "On-device smart cleanup failed: %{public}@", reason)
            return (safeFallback, .smartCleanupFallback(reason: reason), "", nil)
        }
    }

    /// Cleanup settings for a dictation landing in `context`, including the
    /// user's standing writing-style dial for that kind of app.
    private func cleanupSettings(
        for context: AppContext,
        customVocabulary: String,
        wordCorrections: String,
        customSystemPrompt: String,
        customContextPrompt: String,
        outputLanguage: String
    ) -> DictationCleanupSettings {
        DictationCleanupSettings(
            customVocabulary: customVocabulary,
            wordCorrections: wordCorrections,
            customSystemPrompt: customSystemPrompt,
            customContextPrompt: customContextPrompt,
            outputLanguage: outputLanguage,
            punctuationStyle: punctuationStyle,
            formality: writingFormality(for: AppWritingContext.classify(
                appName: context.appName,
                bundleIdentifier: context.bundleIdentifier,
                windowTitle: context.windowTitle
            ))
        )
    }

    /// The deterministic pass, in this order: pause punctuation, fillers and
    /// stutters, the user's own "heard -> written" rules, then the automatic
    /// term fix, which therefore can never pre-empt a rule the user wrote.
    /// It is Basic cleanup, Smart cleanup's input, and its fallback — for a
    /// whole dictation and for each part cleaned while the user speaks.
    private func basicCleanup(_ rawTranscript: String, settings: DictationCleanupSettings, context: AppContext) async -> String {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let tidied = settings.tidied(settings.restrainingPausePunctuation(trimmed))
        let deterministic = await correctMisheardTerms(
            in: tidied,
            bundleID: context.bundleIdentifier,
            documentURL: context.documentURL
        )
        return deterministic.isEmpty ? trimmed : deterministic
    }

    /// How long release waits for a part the model is still cleaning before
    /// using that part's deterministic text instead.
    private static let streamedPartWaitOnRelease: TimeInterval = 1.5

    /// The release half of streamed Smart cleanup. The parts cleaned while
    /// the user spoke must be an exact prefix of the final transcript; the
    /// tail after them is cleaned through the single-shot Smart path,
    /// continuing the last part. Each model-cleaned part gets the
    /// single-shot path's final enforcement; parts that fell back to basic
    /// cleanup already had it. Nil means the streamed work is discarded.
    private func joinStreamedCleanup(
        _ streamedCleanup: StreamingSmartCleanup,
        transcript: String,
        context: AppContext,
        settings: DictationCleanupSettings,
        smartSessionID: UUID?
    ) async -> (finalTranscript: String, outcome: TranscriptProcessingOutcome, prompt: String, replacementTarget: String?)? {
        let started = Date()
        guard let streamed = await streamedCleanup.finish(waitingAtMost: Self.streamedPartWaitOnRelease),
              let tail = StreamedCleanupAssembly.remainingTail(of: transcript, afterStreamed: streamed.parts.map(\.raw)) else {
            return nil
        }
        var outputs = streamed.parts.map { (text: $0.output, cleanedByModel: $0.cleanedByModel) }
        var prompts = streamed.parts.map(\.prompt)
        let tailResult: StreamedCleanupSummary.Tail
        if tail.isEmpty {
            tailResult = .empty
        } else {
            let tailFallback = await basicCleanup(tail, settings: settings, context: context)
            switch await AppleFoundationModelsPostProcessor.shared.attemptCleanup(
                tailFallback,
                context: context,
                settings: settings,
                textBeforeCaret: nil,
                precedingDictation: streamed.partBeforeTail,
                sessionID: smartSessionID
            ) {
            case .cleaned(let text, let prompt, _):
                outputs.append((text, true))
                prompts.append(prompt)
                tailResult = .cleanedByModel
            case .skipped:
                outputs.append((tailFallback, false))
                tailResult = .basic
            case .failed(let reason, _):
                os_log(.error, log: recordingLog, "On-device smart cleanup of the tail failed: %{public}@", reason)
                outputs.append((tailFallback, false))
                tailResult = .basic
            }
        }
        let summary = StreamedCleanupSummary(
            partsCleanedByModel: streamed.parts.filter(\.cleanedByModel).count,
            partsTotal: streamed.parts.count,
            tail: tailResult,
            releaseSeconds: Date().timeIntervalSince(started)
        )
        return (
            StreamedCleanupAssembly.assemble(outputs, enforcing: settings.enforcingPreferences(on:)),
            .smartCleanupStreamed(summary),
            prompts.filter { !$0.isEmpty }.joined(separator: "\n\n"),
            nil
        )
    }

    /// Cleans finished sentences while a Smart dictation is still being
    /// spoken, so a long one gets Smart cleanup instead of skipping it for
    /// time. Plain dictation only. Setting the `UserDefaults` key
    /// `streaming_smart_cleanup_enabled` to false turns it off.
    private func makeStreamingSmartCleanup() -> StreamingSmartCleanup? {
        guard smartCleanupMode == .smart, case .dictation = currentSessionIntent,
              StreamingSmartCleanup.shouldStream(outputLanguage: outputLanguage) else {
            return nil
        }
        return StreamingSmartCleanup(
            wakePhrases: wakeCommandsEnabled ? .init(plainMegaphoneEnabled: plainMegaphoneWakeWordEnabled) : nil,
            operations: .init(
                isAvailable: {
                    await AppleFoundationModelsPostProcessor.shared.availability() == .available
                },
                prepareSession: {
                    await AppleFoundationModelsPostProcessor.shared.prewarmSessionForNextPart()
                },
                basicCleanup: { [weak self] raw, context in
                    guard let self else { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
                    return await self.basicCleanup(
                        raw,
                        settings: self.liveCleanupSettings(for: context),
                        context: context
                    )
                },
                smartCleanup: { [weak self] input, context, precedingPart, timeout in
                    guard let self else { return .failed(reason: "dictation ended", kind: .cancelled) }
                    // A fresh session per part (sessions keep their
                    // transcript), timed by the dictation's own budget.
                    return await AppleFoundationModelsPostProcessor.shared.attemptPartCleanup(
                        input,
                        context: context,
                        settings: self.liveCleanupSettings(for: context),
                        // The first part continues the caret text; later ones
                        // the previous part, which is never stripped.
                        textBeforeCaret: precedingPart == nil ? context.textBeforeCaret : nil,
                        precedingDictation: precedingPart,
                        timeout: timeout
                    )
                }
            )
        )
    }

    /// The settings processTranscript is given on release, read now.
    private func liveCleanupSettings(for context: AppContext) -> DictationCleanupSettings {
        cleanupSettings(
            for: context,
            customVocabulary: dictionaryVocabulary,
            wordCorrections: wordCorrections,
            customSystemPrompt: customSystemPrompt,
            customContextPrompt: customContextPrompt,
            outputLanguage: outputLanguage
        )
    }

    /// Resolve the final transcript, trying sources in priority order:
    ///   1. the streaming SpeechAnalyzer session — the audio was analyzed
    ///      while the user was still speaking, so this is near-instant
    ///   2. on-device analysis of the recorded file — fallback when the
    ///      streaming session failed to start or produced nothing
    private func resolveRawTranscript(
        streamingSession: SpeechAnalyzerStreamingSession?,
        fileURL: URL
    ) async throws -> (text: String, fromStreamingSession: Bool) {
        if let streamingSession {
            do {
                try Task.checkCancellation()
                let transcript = try await withTaskCancellationHandler {
                    try await streamingSession.commitAndAwaitFinal()
                } onCancel: {
                    streamingSession.cancel()
                }
                if !transcript.isEmpty { return (transcript, true) }
                // Empty result: fall through to file-based analysis.
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                os_log(.error, log: recordingLog, "streaming transcription failed, falling back to file: %{public}@",
                       error.localizedDescription)
                streamingSession.cancel()
            }
        }
        return (try await transcribeAudioFile(fileURL), false)
    }

    /// A hotkey tap too short to hold speech: no history entry, no saved
    /// audio, and the overlay goes away quietly.
    @MainActor
    private func discardAccidentalTap(audioFileName: String?) {
        os_log(.info, log: recordingLog, "Discarded accidental hotkey tap: no speech in a very short recording")
        if let audioFileName {
            Self.deleteAudioFile(audioFileName)
        }
        transcriptionTask = nil
        transcribingAudioFileName = nil
        isTranscribing = false
        endCriticalDictationActivity()
        debugStatusMessage = "Ignored accidental tap"
        statusText = "Ready"
        clearPendingOverlayDismissToken()
        overlayManager.dismiss()
        audioRecorder.cleanup()
        refreshAvailableMicrophonesIfNeeded()
    }

    private func stopAndTranscribe() {
        cancelPendingShortcutStart()
        cancelRecordingInitializationTimer()
        shortcutSessionController.reset()
        isMouseHoldSessionActive = false
        activeRecordingTriggerMode = nil
        let sessionIntent = currentSessionIntent
        let cleanupSessionID = smartCleanupSessionID
        smartCleanupSessionID = nil
        // Text finalised from here on belongs to the release, not a new part.
        streamingSmartCleanup?.stopStartingParts()
        currentSessionIntent = .dictation
        audioRecorder.onRecordingReady = nil
        audioRecorder.onRecordingFailure = nil
        audioLevelCancellable?.cancel()
        audioLevelCancellable = nil
        debugStatusMessage = "Preparing audio"
        let sessionContext = capturedContext
        let inFlightContextTask = contextCaptureTask
        capturedContext = nil
        contextCaptureTask = nil
        lastRawTranscript = ""
        lastPostProcessedTranscript = ""
        lastContextSummary = ""
        lastPostProcessingStatus = ""
        lastPostProcessingPrompt = ""
        lastContextScreenshotDataURL = nil
        lastContextScreenshotStatus = "No screenshot"
        isRecording = false
        restoreAudioInterruptionIfNeeded()
        isTranscribing = true
        statusText = "Preparing audio..."
        errorMessage = nil
        playStopSound()
        overlayManager.showTranscribing()
        audioRecorder.stopRecording { [weak self] fileURL in
            guard let self else { return }
            guard let fileURL else {
                self.isTranscribing = false
                self.tearDownNativeStreamingSession()
                self.audioRecorder.cleanup()
                self.endCriticalDictationActivity()
                self.errorMessage = "No audio recorded"
                self.statusText = "Error"
                self.overlayManager.dismiss()
                self.refreshAvailableMicrophonesIfNeeded()
                return
            }

            guard self.isTranscribing else {
                self.tearDownNativeStreamingSession()
                self.audioRecorder.cleanup()
                self.refreshAvailableMicrophonesIfNeeded()
                return
            }

            let savedAudioFile = Self.saveAudioFile(from: fileURL)
            let transcriptionFileURL = savedAudioFile?.fileURL ?? fileURL
            self.transcribingAudioFileName = savedAudioFile?.fileName
            self.statusText = "Transcribing..."
            self.debugStatusMessage = "Transcribing audio"

            let activeStreamingSession = self.nativeStreamingSession
            self.nativeStreamingSession = nil
            let activeStreamingCleanup = self.streamingSmartCleanup
            self.streamingSmartCleanup = nil
            self.audioRecorder.onPCM16Samples = nil
            self.transcriptionTask?.cancel()
            guard self.isTranscribing else {
                if let savedAudioFile {
                    Self.deleteAudioFile(savedAudioFile.fileName)
                }
                self.transcribingAudioFileName = nil
                activeStreamingSession?.cancel()
                activeStreamingCleanup?.cancel()
                self.audioRecorder.cleanup()
                self.endCriticalDictationActivity()
                self.refreshAvailableMicrophonesIfNeeded()
                return
            }
            self.transcriptionTask = Task {
                defer {
                    // No-op when the session already committed; releases the
                    // analyzer on cancellation/error paths.
                    activeStreamingSession?.cancel()
                    // Likewise a no-op once streamed cleanup was joined.
                    activeStreamingCleanup?.cancel()
                }
                do {
                    async let transcript = self.resolveRawTranscript(
                        streamingSession: activeStreamingSession,
                        fileURL: transcriptionFileURL
                    )
                    let resolvedTranscript = try await transcript
                    let rawTranscript = resolvedTranscript.text
                    let parsedTranscript = Self.parseTranscriptCommands(
                        from: rawTranscript,
                        pressEnterCommandEnabled: self.isPressEnterVoiceCommandEnabled
                    )
                    try Task.checkCancellation()
                    let appContext: AppContext
                    if let sessionContext {
                        appContext = sessionContext
                    } else if let inFlightContext = await inFlightContextTask?.value {
                        appContext = inFlightContext
                    } else {
                        appContext = self.fallbackContextAtStop()
                    }
                    // An Edit-mode decision the hotkey could not make is made
                    // now, before anything looks at the intent.
                    let resolvedIntent = try await self.resolvedIntent(
                        sessionIntent,
                        transcript: parsedTranscript.transcript,
                        context: appContext,
                        cleanupSessionID: cleanupSessionID
                    )
                    let isScratchCommand: Bool
                    if case .dictation = resolvedIntent {
                        isScratchCommand = self.isScratchThatCommandEnabled
                            && ScratchCommandMatcher.matches(parsedTranscript.transcript)
                    } else {
                        isScratchCommand = false
                    }
                    // Capture the parsed raw transcript as lastTranscript before
                    // post-processing runs. If anything after this throws or focus
                    // shifts mid-paste, the Paste Again shortcut still has the raw
                    // text instead of the previous dictation's stale value.
                    // Scratch commands never paste, so they keep the previous
                    // transcript available for Paste Again instead.
                    let bootstrapTranscript = parsedTranscript.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !isScratchCommand, !bootstrapTranscript.isEmpty {
                        await MainActor.run { [weak self] in
                            self?.lastTranscript = bootstrapTranscript
                        }
                    }
                    let previousText = await MainActor.run {
                        self.recentTextForWakeCommand(in: appContext, now: Date())
                    }
                    try Task.checkCancellation()
                    if isScratchCommand {
                        await MainActor.run {
                            guard self.isTranscribing else { return }
                            self.completeScratchCommand(
                                previousText: previousText,
                                rawTranscript: parsedTranscript.transcript,
                                context: appContext,
                                audioFileName: savedAudioFile?.fileName
                            )
                        }
                        return
                    }
                    await MainActor.run { [weak self] in
                        self?.debugStatusMessage = "Running post-processing"
                    }
                    let result = await self.processTranscript(
                        parsedTranscript.transcript,
                        intent: resolvedIntent,
                        context: appContext,
                        customVocabulary: self.dictionaryVocabulary,
                        wordCorrections: self.wordCorrections,
                        customSystemPrompt: self.customSystemPrompt,
                        customContextPrompt: self.customContextPrompt,
                        outputLanguage: self.outputLanguage,
                        cleanupMode: self.smartCleanupMode,
                        wakeCommandsEnabled: self.wakeCommandsEnabled,
                        plainMegaphoneWakeWordEnabled: self.plainMegaphoneWakeWordEnabled,
                        previousText: previousText,
                        smartSessionID: cleanupSessionID,
                        // Streamed work only matches what the streaming
                        // session heard, never the file fallback.
                        streamedCleanup: resolvedTranscript.fromStreamingSession ? activeStreamingCleanup : nil
                    )
                    try Task.checkCancellation()
                    let recordedDuration = parsedTranscript.transcript.isEmpty
                        ? AccidentalTap.recordedDuration(of: transcriptionFileURL)
                        : nil

                    await MainActor.run {
                        guard self.isTranscribing else { return }
                        if AccidentalTap.shouldDiscard(
                            rawTranscript: parsedTranscript.transcript,
                            pressesEnter: parsedTranscript.shouldPressEnterAfterPaste,
                            recordedDuration: recordedDuration
                        ) {
                            self.discardAccidentalTap(audioFileName: savedAudioFile?.fileName)
                            return
                        }
                        self.lastContextSummary = appContext.contextSummary
                        self.lastContextScreenshotDataURL = nil
                        self.lastContextScreenshotStatus = "Not captured (local-only)"
                        self.lastContextAppName = appContext.appName ?? ""
                        self.lastContextBundleIdentifier = appContext.bundleIdentifier ?? ""
                        self.lastContextWindowTitle = appContext.windowTitle ?? ""
                        self.lastContextSelectedText = appContext.selectedText ?? ""
                        self.lastContextLLMPrompt = ""
                        let trimmedRawTranscript = parsedTranscript.transcript
                        // Two texts from here on: what was said, and what is
                        // pasted, which may end with a spoken-prompt flag.
                        // History keeps the pasted text, because follow-ups
                        // (scratch, replace, revert) look for it before the
                        // caret; everything else gets the spoken text.
                        let spokenTranscript = result.finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedFinalTranscript: String
                        let flaggedFor: pid_t?
                        if let replaced = result.replacementTarget {
                            trimmedFinalTranscript = PromptOriginFlag.isEnabled()
                                ? PromptOriginFlag.keepingMarker(of: replaced, on: spokenTranscript)
                                : spokenTranscript
                            flaggedFor = nil
                        } else {
                            (trimmedFinalTranscript, flaggedFor) = self.markingSpokenPrompt(
                                spokenTranscript,
                                outcome: result.outcome,
                                intent: resolvedIntent,
                                context: appContext,
                                submitsPrompt: parsedTranscript.shouldPressEnterAfterPaste
                            )
                        }
                        let processingStatus = Self.statusMessage(
                            for: result.outcome,
                            parsedTranscript: parsedTranscript
                        )
                        self.lastPostProcessingPrompt = result.prompt
                        self.lastRawTranscript = trimmedRawTranscript
                        self.lastPostProcessedTranscript = trimmedFinalTranscript
                        self.lastPostProcessingStatus = processingStatus
                        if case .dictation = resolvedIntent {
                            switch result.outcome {
                            case .deterministicCleanup, .smartCleanupSucceeded, .smartCleanupSkipped, .smartCleanupStreamed:
                                // Learn from what was heard, not from text the
                                // app already rewrote, so its own corrections
                                // never train it. The spell check only runs if
                                // a capitalised word needs judging.
                                var unknownWords: Set<String>?
                                let candidates = DictionaryTermLearner.candidates(from: trimmedRawTranscript) { word in
                                    let unknown = unknownWords ?? self.wordsUnknownToSpellChecker(
                                        in: DictionaryTermLearner.spellCheckInput(for: trimmedRawTranscript)
                                    )
                                    unknownWords = unknown
                                    return !unknown.contains(word)
                                }
                                DictionaryStore.shared.observe(candidateTerms: candidates)
                            default:
                                break
                            }
                            if !spokenTranscript.isEmpty {
                                DictionaryStore.shared.recordUsage(in: spokenTranscript)
                            }
                        }
                        self.recordPipelineHistoryEntry(
                            rawTranscript: trimmedRawTranscript,
                            postProcessedTranscript: trimmedFinalTranscript,
                            postProcessingPrompt: result.prompt,
                            systemPrompt: Self.resolvedSystemPrompt(self.customSystemPrompt),
                            context: appContext,
                            processingStatus: processingStatus,
                            intent: resolvedIntent,
                            audioFileName: savedAudioFile?.fileName
                        )
                        self.transcriptionTask = nil
                        self.transcribingAudioFileName = nil
                        self.lastTranscript = spokenTranscript
                        self.isTranscribing = false
                        self.endCriticalDictationActivity()
                        self.debugStatusMessage = "Done"
                        let completionStatusText = self.preserveClipboard ? "Pasted at cursor!" : "Copied to clipboard!"
                        let enterOnlyStatusText = "Pressed Enter"
                        let shouldPressEnterAfterPaste = parsedTranscript.shouldPressEnterAfterPaste

                        if trimmedFinalTranscript.isEmpty {
                            self.statusText = shouldPressEnterAfterPaste ? enterOnlyStatusText : "Nothing to transcribe"
                            self.clearPendingOverlayDismissToken()
                            if !self.showPostTranscriptionUpdateReminderIfNeeded() {
                                self.overlayManager.dismiss()
                            }
                            if shouldPressEnterAfterPaste {
                                self.pressEnterWhenShortcutReleased()
                            }
                        } else {
                            self.statusText = completionStatusText
                            // Basic cleanup standing in for Smart is not a
                            // failure: the dictation is pasted either way,
                            // and the Run Log says which cleanup ran.
                            self.clearPendingOverlayDismissToken()
                            if !self.showPostTranscriptionUpdateReminderIfNeeded() {
                                self.overlayManager.dismiss()
                            }

                            let writtenClipboardRestore = self.writeTranscriptToPasteboard(trimmedFinalTranscript)
                            self.pasteAtCursorWhenShortcutReleased(performPaste: false) {
                                var pendingClipboardRestore = writtenClipboardRestore
                                let replacementSelected = result.replacementTarget.map {
                                    self.contextService.selectTextImmediatelyBeforeCaret(matching: $0)
                                }
                                // The flag was decided a moment ago; the
                                // paste happens now. If another app came to
                                // the front, or the text this replaces was
                                // not found, the words go out without it.
                                let pastedTranscript = trimmedFinalTranscript == spokenTranscript
                                    ? spokenTranscript
                                    : PromptOriginFlag.textToPaste(
                                        flagged: trimmedFinalTranscript,
                                        spoken: spokenTranscript,
                                        flaggedFor: flaggedFor,
                                        frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                        replacementSelected: replacementSelected
                                    )
                                if pastedTranscript != trimmedFinalTranscript {
                                    pendingClipboardRestore = self.replacePasteboardTranscript(
                                        with: pastedTranscript,
                                        pending: pendingClipboardRestore
                                    )
                                }
                                if pendingClipboardRestore == nil, pastedTranscript != spokenTranscript {
                                    self.leaveOnClipboard(spokenTranscript, insteadOf: pastedTranscript)
                                }
                                self.pasteAtCursor()
                                if shouldPressEnterAfterPaste {
                                    self.pressEnterAfterPaste {
                                        self.restoreClipboardIfNeeded(pendingClipboardRestore)
                                    }
                                } else {
                                    self.restoreClipboardIfNeeded(pendingClipboardRestore)
                                }
                            }
                        }

                        self.audioRecorder.cleanup()
                        self.refreshAvailableMicrophonesIfNeeded()

                        self.scheduleReadyStatusReset(after: 3, matching: [completionStatusText, "Nothing to transcribe", enterOnlyStatusText])
                    }
                } catch is CancellationError {
                    await MainActor.run {
                        self.transcriptionTask = nil
                        self.endCriticalDictationActivity()
                    }
                } catch {
                    // An Edit-mode refusal keeps the words in history.
                    let keptTranscript = (error as? EditSelectionError)?.rawTranscript ?? ""
                    let resolvedContext: AppContext
                    if let sessionContext {
                        resolvedContext = sessionContext
                    } else if let inFlightContext = await inFlightContextTask?.value {
                        resolvedContext = inFlightContext
                    } else {
                        resolvedContext = self.fallbackContextAtStop()
                    }
                    await MainActor.run {
                        guard self.isTranscribing else { return }
                        self.transcriptionTask = nil
                        self.transcribingAudioFileName = nil
                        let userFacingErrorMessage = self.formattedTranscriptionError(error)
                        self.errorMessage = userFacingErrorMessage
                        self.isTranscribing = false
                        self.endCriticalDictationActivity()
                        self.statusText = "Error"
                        self.overlayManager.showError(userFacingErrorMessage)
                        self.lastPostProcessedTranscript = ""
                        self.lastRawTranscript = keptTranscript
                        self.lastContextSummary = ""
                        self.lastPostProcessingStatus = "Error: \(error.localizedDescription)"
                        self.lastPostProcessingPrompt = ""
                        self.lastContextScreenshotDataURL = nil
                        self.lastContextScreenshotStatus = "Not captured (local-only)"
                        self.recordPipelineHistoryEntry(
                            rawTranscript: keptTranscript,
                            postProcessedTranscript: "",
                            postProcessingPrompt: "",
                            systemPrompt: Self.resolvedSystemPrompt(self.customSystemPrompt),
                            context: resolvedContext,
                            processingStatus: "Error: \(error.localizedDescription)",
                            intent: sessionIntent,
                            audioFileName: savedAudioFile?.fileName
                        )
                        self.audioRecorder.cleanup()
                        self.refreshAvailableMicrophonesIfNeeded()
                    }
                }
            }
        }
    }

    static func resolvedSystemPrompt(_ customSystemPrompt: String) -> String {
        customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AppleFoundationModelsPostProcessor.dictationInstructions
            : customSystemPrompt
    }

    private func recordPipelineHistoryEntry(
        rawTranscript: String,
        postProcessedTranscript: String,
        postProcessingPrompt: String,
        systemPrompt: String,
        context: AppContext,
        processingStatus: String,
        intent: SessionIntent,
        audioFileName: String? = nil
    ) {
        let newEntry = PipelineHistoryItem(
            intent: intent.persistedIntent,
            selectedText: intent.persistedSelectedText,
            capturedSelection: context.selectedText,
            timestamp: Date(),
            rawTranscript: rawTranscript,
            postProcessedTranscript: postProcessedTranscript,
            postProcessingPrompt: postProcessingPrompt,
            systemPrompt: systemPrompt,
            contextSummary: context.contextSummary,
            contextSystemPrompt: nil,
            contextPrompt: nil,
            contextScreenshotDataURL: nil,
            contextScreenshotStatus: "Not captured (local-only)",
            postProcessingStatus: processingStatus,
            debugStatus: debugStatusMessage,
            customVocabulary: dictionaryVocabulary,
            audioFileName: audioFileName,
            contextAppName: context.appName,
            contextBundleIdentifier: context.bundleIdentifier,
            contextWindowTitle: context.windowTitle
        )
        do {
            let removedAudioFileNames = try pipelineHistoryStore.append(newEntry, maxCount: maxPipelineHistoryCount)
            for audioFileName in removedAudioFileNames {
                Self.deleteAudioFile(audioFileName)
            }
            pipelineHistory = pipelineHistoryStore.loadAllHistory()
        } catch {
            errorMessage = "Unable to save run history entry: \(error.localizedDescription)"
        }
    }

    /// Terminal handling for a whole-utterance "scratch that" dictation: the
    /// utterance is never pasted; instead the previously inserted dictation
    /// is deleted when it still sits immediately before the caret.
    @MainActor
    private func completeScratchCommand(
        previousText: String?,
        rawTranscript: String,
        context: AppContext,
        audioFileName: String?
    ) {
        lastContextSummary = context.contextSummary
        lastContextScreenshotDataURL = nil
        lastContextScreenshotStatus = "Not captured (local-only)"
        lastContextAppName = context.appName ?? ""
        lastContextBundleIdentifier = context.bundleIdentifier ?? ""
        lastContextWindowTitle = context.windowTitle ?? ""
        lastContextSelectedText = context.selectedText ?? ""
        lastContextLLMPrompt = ""
        lastPostProcessingPrompt = ""
        lastRawTranscript = rawTranscript
        lastPostProcessedTranscript = ""
        transcriptionTask = nil
        transcribingAudioFileName = nil
        isTranscribing = false
        endCriticalDictationActivity()
        debugStatusMessage = "Done"
        clearPendingOverlayDismissToken()
        audioRecorder.cleanup()
        refreshAvailableMicrophonesIfNeeded()

        guard let previousText else {
            finishScratchCommand(
                scratched: false,
                rawTranscript: rawTranscript,
                context: context,
                audioFileName: audioFileName
            )
            return
        }

        // Selecting and deleting synthesizes key events, so wait for the
        // dictation shortcut to be fully released — the same discipline the
        // paste path follows.
        performAfterShortcutReleased { [weak self] in
            guard let self else { return }
            let scratched = self.contextService.selectTextImmediatelyBeforeCaret(matching: previousText)
            if scratched {
                self.pressDelete()
                // Forget the deleted dictation so a second "scratch that"
                // cannot select-and-delete unrelated text that happens to
                // match it.
                self.previousDictationInvalidatedAt = Date()
            }
            self.finishScratchCommand(
                scratched: scratched,
                rawTranscript: rawTranscript,
                context: context,
                audioFileName: audioFileName
            )
        }
    }

    private func finishScratchCommand(
        scratched: Bool,
        rawTranscript: String,
        context: AppContext,
        audioFileName: String?
    ) {
        let status = scratched ? "Scratched last dictation" : "Nothing to scratch"
        lastPostProcessingStatus = status
        recordPipelineHistoryEntry(
            rawTranscript: rawTranscript,
            postProcessedTranscript: "",
            postProcessingPrompt: "",
            systemPrompt: Self.resolvedSystemPrompt(customSystemPrompt),
            context: context,
            processingStatus: status,
            intent: .dictation,
            audioFileName: audioFileName
        )
        statusText = status
        if scratched {
            overlayManager.dismiss()
        } else {
            overlayManager.showError("Nothing to scratch")
        }
        scheduleReadyStatusReset(after: 3, matching: [status])
    }

    /// Start streaming microphone audio into the on-device SpeechAnalyzer.
    /// PCM16 samples (24 kHz mono) are analyzed while the user is still
    /// speaking, so the transcript is essentially ready at stop time. Setup
    /// failures are deferred: they surface in `commitAndAwaitFinal()` and the
    /// pipeline falls back to file-based analysis.
    private func startNativeStreamingSession() {
        let session = SpeechAnalyzerStreamingSession(
            localePreference: transcriptionLanguage,
            vocabulary: speechRecognitionVocabulary
        )
        let streamingCleanup = makeStreamingSmartCleanup()
        streamingSmartCleanup = streamingCleanup
        if let streamingCleanup {
            session.onFinalizedText = { streamingCleanup.receive($0) }
        }
        session.start()
        nativeStreamingSession = session
        audioRecorder.onPCM16Samples = { [weak session] data in
            session?.appendPCM16(data)
        }
    }

    private func tearDownNativeStreamingSession() {
        audioRecorder.onPCM16Samples = nil
        nativeStreamingSession?.cancel()
        nativeStreamingSession = nil
        streamingSmartCleanup?.cancel()
        streamingSmartCleanup = nil
        if let sessionID = smartCleanupSessionID {
            smartCleanupSessionID = nil
            Task { await AppleFoundationModelsPostProcessor.shared.cancel(sessionID: sessionID) }
        }
    }

    private func startContextCapture() {
        contextCaptureTask?.cancel()
        capturedContext = nil
        lastContextSummary = "Collecting app context..."
        lastPostProcessingStatus = ""
        lastContextScreenshotDataURL = nil
        lastContextScreenshotStatus = "Not captured (local-only)"

        // Captured now so a late context can only reach this dictation.
        let streamingSmartCleanup = streamingSmartCleanup
        contextCaptureTask = Task { [weak self] in
            guard let self else { return nil }
            let context = await self.contextService.collectContext()
            streamingSmartCleanup?.provide(context: context)
            await MainActor.run {
                self.capturedContext = context
                self.lastContextSummary = context.contextSummary
                self.lastContextScreenshotDataURL = nil
                self.lastContextScreenshotStatus = "Not captured (local-only)"
                self.lastContextAppName = context.appName ?? ""
                self.lastContextBundleIdentifier = context.bundleIdentifier ?? ""
                self.lastContextWindowTitle = context.windowTitle ?? ""
                self.lastContextSelectedText = context.selectedText ?? ""
                self.lastContextLLMPrompt = ""
                self.lastPostProcessingStatus = "App context captured"
            }
            return context
        }
    }

    /// Resolves `.selectionPending` once the transcript is in (see
    /// `EditSelectionDecision.resolvePending`): Edit mode when the selection
    /// is known, otherwise dictation, which is what the app would have done
    /// without Edit mode. Throws only for manual style with nothing
    /// selected, the refusal the hotkey gives, keeping the words.
    private func resolvedIntent(
        _ intent: SessionIntent,
        transcript: String,
        context: AppContext,
        cleanupSessionID: UUID?
    ) async throws -> SessionIntent {
        guard case .selectionPending(let invocation) = intent else { return intent }
        let resolution = EditSelectionDecision.resolvePending(
            automatic: invocation == .automatic,
            transcriptIsEmpty: transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            session: context.windowContext.map { SelectionReading(text: $0.selectedText, known: $0.selectionKnown) },
            stopReread: {
                let snapshot = self.contextService.collectSelectionSnapshot(retry: true)
                return SelectionReading(text: snapshot.selectedText, known: snapshot.complete)
            }
        )
        if resolution.discardsPreparedEditSession, let cleanupSessionID {
            // Prepared with the Edit instructions at the hotkey; without it
            // cleanup starts a dictation session.
            await AppleFoundationModelsPostProcessor.shared.cancel(sessionID: cleanupSessionID)
        }
        switch resolution {
        case .dictation:
            return .dictation
        case .command(let selectedText):
            return .command(invocation: invocation, selectedText: selectedText)
        case .needsSelection:
            throw EditSelectionError.noSelection(rawTranscript: transcript)
        }
    }

    /// Identity, window title and page URL when the full capture is not
    /// available. The reads run on the window-context queue; this waits a
    /// bounded time for them.
    private func fallbackContextAtStop() -> AppContext {
        contextService.windowOnlyContext(
            currentActivity: "Could not refresh app context at stop time; using text-only post-processing."
        )
    }

    func toggleDebugOverlay() {
        if isDebugOverlayActive {
            stopDebugOverlay()
        } else {
            startDebugOverlay()
        }
    }

    private func startDebugOverlay() {
        isDebugOverlayActive = true
        clearPendingOverlayDismissToken()
        overlayManager.showRecording()

        // Simulate audio levels with a timer
        var phase: Double = 0.0
        debugOverlayTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            phase += 0.15
            // Generate a fake audio level that oscillates like speech
            let base = 0.3 + 0.2 * sin(phase)
            let noise = Float.random(in: -0.15...0.15)
            let level = min(max(Float(base) + noise, 0.0), 1.0)
            self.overlayManager.updateAudioLevel(level)
        }
    }

    private func stopDebugOverlay() {
        debugOverlayTimer?.invalidate()
        debugOverlayTimer = nil
        isDebugOverlayActive = false
        clearPendingOverlayDismissToken()
        overlayManager.dismiss()
    }

    private func clearPendingOverlayDismissToken() {
        pendingOverlayDismissToken = nil
    }

    @MainActor
    private func showPostTranscriptionUpdateReminderIfNeeded() -> Bool {
        if debugShowsUpdateReminderAfterDictation {
            showDebugUpdateAvailableOverlay()
            return true
        }

        let updateManager = UpdateManager.shared
        guard updateManager.shouldShowPostTranscriptionReminder() else { return false }

        let dismissToken = UUID()
        pendingOverlayDismissToken = dismissToken
        updateManager.markPostTranscriptionReminderShown()
        overlayManager.showUpdateAvailable(version: updateManager.latestReleaseVersion)

        DispatchQueue.main.asyncAfter(deadline: .now() + postTranscriptionUpdateReminderDuration) { [weak self] in
            guard let self, self.pendingOverlayDismissToken == dismissToken else { return }
            self.pendingOverlayDismissToken = nil
            self.overlayManager.dismiss()
        }

        return true
    }

    @MainActor
    func showDebugUpdateAvailableOverlay() {
        let updateManager = UpdateManager.shared
        let version = updateManager.latestReleaseVersion.isEmpty ? "9.9.9" : updateManager.latestReleaseVersion
        let dismissToken = UUID()
        if isDebugOverlayActive || debugOverlayTimer != nil {
            stopDebugOverlay()
        }
        pendingOverlayDismissToken = dismissToken
        overlayManager.showUpdateAvailable(version: version)

        DispatchQueue.main.asyncAfter(deadline: .now() + postTranscriptionUpdateReminderDuration) { [weak self] in
            guard let self, self.pendingOverlayDismissToken == dismissToken else { return }
            self.pendingOverlayDismissToken = nil
            self.overlayManager.dismiss()
        }
    }

    @MainActor
    private func handleUpdateOverlayPressed() {
        clearPendingOverlayDismissToken()
        overlayManager.dismiss()
        selectedSettingsTab = .general
        NotificationCenter.default.post(name: .showSettings, object: nil)

        DispatchQueue.main.async {
            if UpdateManager.shared.updateAvailable {
                UpdateManager.shared.showUpdateAlert()
            }
        }
    }

    func toggleDebugPanel() {
        selectedSettingsTab = .runLog
        NotificationCenter.default.post(name: .showSettings, object: nil)
    }

    private func pasteAtCursor() {
        let source = CGEventSource(stateID: .hidSystemState)
        let vKeyCode = keyCodeForCharacter("v") ?? 9

        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true)
        keyDown?.flags = .maskCommand
        keyDown?.post(tap: .cgSessionEventTap)

        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        keyUp?.flags = .maskCommand
        keyUp?.post(tap: .cgSessionEventTap)
    }

    private func keyCodeForCharacter(_ character: String) -> CGKeyCode? {
        guard let char = character.lowercased().utf16.first else { return nil }
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let layoutDataRef = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = unsafeBitCast(layoutDataRef, to: CFData.self) as Data
        return layoutData.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) -> CGKeyCode? in
            guard let layout = ptr.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return nil
            }
            for keyCode in UInt16(0)..<UInt16(128) {
                var chars = [UniChar](repeating: 0, count: 4)
                var charCount = 0
                var deadKeyState: UInt32 = 0
                let status = UCKeyTranslate(
                    layout, keyCode, UInt16(kUCKeyActionDisplay), 0,
                    UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeyState, 4, &charCount, &chars
                )
                if status == noErr, charCount > 0, chars[0] == char {
                    return CGKeyCode(keyCode)
                }
            }
            return nil
        }
    }

    private func pressEnter() {
        let source = CGEventSource(stateID: .hidSystemState)

        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true)
        keyDown?.post(tap: .cgSessionEventTap)

        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)
        keyUp?.post(tap: .cgSessionEventTap)
    }

    /// Synthesizes a Delete (backspace, kVK_Delete = 51) key press. With the
    /// previous dictation selected via `selectTextImmediatelyBeforeCaret`, a
    /// single Delete removes the whole selection.
    private func pressDelete() {
        let source = CGEventSource(stateID: .hidSystemState)

        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: true)
        keyDown?.post(tap: .cgSessionEventTap)

        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: false)
        keyUp?.post(tap: .cgSessionEventTap)
    }

    /// Which prompts already carry the spoken-prompt flag.
    @MainActor private var promptOriginFlags = PromptOriginFlag()

    /// What a finished dictation is, as far as the spoken-prompt flag goes.
    /// Exhaustive on purpose: a new outcome has to be placed.
    private static func pastedKind(_ outcome: TranscriptProcessingOutcome, intent: SessionIntent) -> PromptOriginFlag.Pasted {
        guard case .dictation = intent else { return .other }
        switch outcome {
        case .deterministicCleanup, .smartCleanupSucceeded, .smartCleanupFallback, .smartCleanupSkipped,
             .smartCleanupStreamed:
            return .cleanedDictation
        case .preservedExactWording:
            return .exactWording
        case .skippedEmptyRawTranscript, .voiceMacro, .commandModeSucceeded, .commandModeFailedFallback,
             .wakeCommandSucceeded, .wakeCommandFailedFallback, .transformApplied:
            return .other
        }
    }

    /// A cleaned dictation about to be pasted into a Claude or OpenAI prompt
    /// box gets that vendor's own "this was spoken" flag appended, once per
    /// prompt (see `PromptOriginFlag`). Where the paste will land is read
    /// again here, just before it happens, and only when the dictation
    /// started in such a prompt box, so every other dictation pays nothing.
    /// Returns the text to paste and, when a flag was added, the app it was
    /// added for.
    @MainActor
    private func markingSpokenPrompt(
        _ transcript: String,
        outcome: TranscriptProcessingOutcome,
        intent: SessionIntent,
        context: AppContext,
        submitsPrompt: Bool
    ) -> (text: String, flaggedFor: pid_t?) {
        let enabled = PromptOriginFlag.isEnabled()
        let applies = PromptOriginFlag.applies(to: Self.pastedKind(outcome, intent: intent), enabled: enabled)
        guard enabled, applies || submitsPrompt,
              let start = context.windowContext, PromptSurface.classify(start) != .none,
              let target = PromptOriginFlag.target(start: start, atPaste: contextService.pasteDestination())
        else { return (transcript, nil) }
        let marked = applies ? promptOriginFlags.text(for: transcript, target: target, now: Date()) : transcript
        // "Press enter" sends the prompt, so the next dictation starts a new one.
        if submitsPrompt { promptOriginFlags.promptWasSubmitted(to: target.destination) }
        return (marked, marked == transcript ? nil : target.destination.processID)
    }

    /// Writes the final transcript to the system pasteboard.
    /// Also handles appending necessary trailing spaces, declaring transient
    /// types for clipboard managers, and saving the clipboard state for later restoration.
    /// - Parameter transcript: The text to be pasted.
    /// - Returns: A `PendingClipboardRestore` object if clipboard preservation is enabled, otherwise nil.
    private func writeTranscriptToPasteboard(_ transcript: String) -> PendingClipboardRestore? {
        let pasteboard = NSPasteboard.general
        let snapshot = preserveClipboard ? PreservedPasteboardSnapshot(pasteboard: pasteboard) : nil
        let written = putOnPasteboard(transcript)
        guard let snapshot else { return nil }
        return PendingClipboardRestore(
            snapshot: snapshot,
            expectedChangeCount: pasteboard.changeCount,
            writtenTranscript: written
        )
    }

    /// Swaps a transcript already written for pasting for another one,
    /// keeping the clipboard contents that were saved before the first.
    private func replacePasteboardTranscript(
        with transcript: String,
        pending: PendingClipboardRestore?
    ) -> PendingClipboardRestore? {
        let written = putOnPasteboard(transcript)
        guard let pending else { return nil }
        return PendingClipboardRestore(
            snapshot: pending.snapshot,
            expectedChangeCount: NSPasteboard.general.changeCount,
            writtenTranscript: written
        )
    }

    /// With the clipboard left holding the dictation, it should hold what
    /// was said, not the flag added for one prompt box: the next Cmd-V may
    /// go anywhere.
    private func leaveOnClipboard(_ spoken: String, insteadOf pasted: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + clipboardRestoreDelay) {
            let current = NSPasteboard.general.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard current == pasted else { return }
            _ = self.putOnPasteboard(spoken)
        }
    }

    /// Writes `transcript` to the pasteboard and returns exactly what was written.
    private func putOnPasteboard(_ transcript: String) -> String {
        let pasteboard = NSPasteboard.general

        // Append a space when ending with sentence-ending punctuation so the
        // next dictation does not jam against the prior period.
        let textToWrite: String
        if let last = transcript.last, ".!?".contains(last) || PromptOriginFlag.endsWithMarker(transcript) {
            textToWrite = transcript + " "
        } else {
            textToWrite = transcript
        }

        if keepDictationInClipboardHistory {
            // Plain write so clipboard managers record the dictation in history.
            pasteboard.clearContents()
            pasteboard.setString(textToWrite, forType: .string)
        } else {
            // Declare standard transient types alongside .string so well-behaved
            // clipboard managers (Maccy, Raycast, Paste, Clipy, Flycut, etc.) skip
            // recording this entry in their history. The text still pastes normally
            // via Cmd-V — only clipboard history is affected.
            //
            // See: https://github.com/nicke5012/TransientPasteboardType
            let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
            let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
            let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
            let legacyTransientType = NSPasteboard.PasteboardType("de.petermaurer.TransientPasteboardType")

            pasteboard.declareTypes([
                .string,
                transientType,
                concealedType,
                autoGeneratedType,
                legacyTransientType
            ], owner: nil)

            pasteboard.setString(textToWrite, forType: .string)

            // Populate empty values for the marker types — some clipboard managers
            // check the data presence rather than just the declared type.
            pasteboard.setString("", forType: transientType)
            pasteboard.setString("", forType: concealedType)
            pasteboard.setString("", forType: autoGeneratedType)
            pasteboard.setString("", forType: legacyTransientType)
        }
        return textToWrite
    }

    private func restoreClipboardIfNeeded(_ pendingRestore: PendingClipboardRestore?) {
        guard let pendingRestore else { return }

        // Some apps consume Cmd-V asynchronously, so restoring too quickly can paste
        // the pre-dictation clipboard instead of the transcript.
        DispatchQueue.main.asyncAfter(deadline: .now() + clipboardRestoreDelay) {
            let pasteboard = NSPasteboard.general
            // A bare changeCount check is too strict: browsers, iCloud Universal
            // Clipboard sync, and other background apps bump the change count
            // without the user copying anything, which left the transcript
            // stranded on the clipboard. Restore when nothing changed, or when the
            // clipboard still holds exactly the transcript we wrote (so the user
            // has not deliberately copied something new that we would clobber).
            let clipboardStillHoldsTranscript =
                pasteboard.string(forType: .string) == pendingRestore.writtenTranscript
            guard pasteboard.changeCount == pendingRestore.expectedChangeCount
                || clipboardStillHoldsTranscript else { return }
            pendingRestore.snapshot.restore(to: pasteboard)
        }
    }

    private func performAfterShortcutReleased(attempt: Int = 0, action: @escaping () -> Void) {
        let maxAttempts = 24
        if hotkeyManager.hasPressedShortcutInputs && attempt < maxAttempts {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                self?.performAfterShortcutReleased(attempt: attempt + 1, action: action)
            }
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + pasteAfterShortcutReleaseDelay) {
            action()
        }
    }

    private func pasteAtCursorWhenShortcutReleased(
        performPaste: Bool = true,
        completion: (() -> Void)? = nil
    ) {
        performAfterShortcutReleased { [weak self] in
            if performPaste {
                self?.pasteAtCursor()
            }
            completion?()
        }
    }

    private func pressEnterWhenShortcutReleased(completion: (() -> Void)? = nil) {
        performAfterShortcutReleased { [weak self] in
            self?.pressEnter()
            completion?()
        }
    }

    private func pressEnterAfterPaste(completion: (() -> Void)? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + pressEnterAfterPasteDelay) { [weak self] in
            self?.pressEnter()
            completion?()
        }
    }

    private func cancelRecordingInitializationTimer() {
        recordingInitializationTimer?.cancel()
        recordingInitializationTimer = nil
    }

    private func scheduleReadyStatusReset(after delay: TimeInterval, matching statuses: Set<String>? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            if let statuses, !statuses.contains(self.statusText) {
                return
            }
            self.statusText = "Ready"
        }
    }
}
