import Foundation

/// Marks a dictated prompt as spoken, for the AI tool it is going to.
///
/// Claude Code and Codex each record, in their own client protocol, that a
/// prompt was spoken rather than typed (`text_not_typed`; `used_dictation`,
/// carried as `codex_app_used_dictation`). Text arriving through the prompt
/// box cannot set those fields, so the same key is written at the end of the
/// prompt instead, in the vendor's own spelling, where the model can read it.
///
/// This puts text the user did not say into what they send, so the rules
/// lean hard toward leaving it out: the flag goes only where the paste is
/// certain to land in that vendor's prompt box, judged from a reading taken
/// at the moment of the paste, and once per prompt rather than once per
/// dictation.
struct PromptOriginFlag {
    typealias Vendor = PromptSurface.Vendor

    // MARK: Which pastes are marked

    /// What a finished dictation is, as far as marking goes.
    enum Pasted {
        /// The user's own words, tidied or cleaned.
        case cleanedDictation
        /// Exact mode: the words as spoken, nothing added.
        case exactWording
        /// A command, an edit of a selection, a transform, a macro.
        case other
    }

    static func applies(to pasted: Pasted, enabled: Bool) -> Bool {
        enabled && pasted == .cleanedDictation
    }

    static let storageKey = "prompt_origin_flag_enabled"

    /// On unless the user has turned it off.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: storageKey) == nil || defaults.bool(forKey: storageKey)
    }

    // MARK: Where a paste is going

    /// The app a prompt is typed into. Not narrower than that: window
    /// titles change while an agent works, so they cannot tell one prompt
    /// from the next. Two agent sessions in one terminal app therefore
    /// share a clock, and the second can go without a flag.
    struct Destination: Hashable {
        let processID: Int32
    }

    /// A paste that is certain to land in a vendor's prompt box.
    struct Target: Equatable {
        let vendor: Vendor
        let destination: Destination
        /// Everything in the prompt box (a web page or desktop app). It
        /// says for itself whether the prompt is already flagged. Nil in a
        /// terminal, whose screen holds earlier prompts too.
        let fieldText: String?
        /// The last few lines before the cursor in a terminal. They can
        /// show that the flag is there; not seeing it proves nothing.
        let recentText: String?
    }

    /// The prompt box a paste made now would land in, or nil when that is
    /// not certain. `start` is what was in front when recording began and
    /// `atPaste` a reading taken just before the paste. Both must be the
    /// same vendor's prompt surface in the same app: someone who switched
    /// app or tab while speaking gets their words, without the flag. In a
    /// browser or a desktop app the focused element must also be a
    /// multi-line text box whose text could be read, which rules out the
    /// address bar, a find bar, and search and rename fields; on a web page
    /// it must carry the site's own label for its prompt box as well, which
    /// rules out a document editor beside the chat and the feedback and
    /// instruction boxes in its dialogs.
    static func target(
        start: WindowContextSnapshot?,
        atPaste: WindowContextSnapshot?,
        homeDirectory: String = NSHomeDirectory()
    ) -> Target? {
        guard let start, let atPaste,
              let processID = atPaste.processIdentifier, processID == start.processIdentifier else { return nil }
        let surface = PromptSurface.classify(atPaste, homeDirectory: homeDirectory)
        guard surface == PromptSurface.classify(start, homeDirectory: homeDirectory) else { return nil }
        let vendor: Vendor
        let kind: PromptSurface.Kind
        switch surface {
        case .claude(let found): (vendor, kind) = (.claude, found)
        case .openAI(let found): (vendor, kind) = (.openAI, found)
        case .none: return nil
        }
        switch kind {
        case .cli:
            // The terminal app's own one-line fields (find bar, tab rename,
            // settings) are not the agent's prompt. Not every terminal
            // reports what has focus, so an unknown role is let through.
            guard !CaretText.isSingleLineField(role: atPaste.focusedRole),
                  !isShellOrMemoryLine(atPaste.textBeforeCaret) else { return nil }
            // A terminal's screen holds earlier prompts too, so its text
            // is never taken as the whole prompt.
            return Target(
                vendor: vendor,
                destination: Destination(processID: processID),
                fieldText: nil,
                recentText: atPaste.textBeforeCaret
            )
        case .web, .app:
            guard atPaste.focusedRole == CaretText.textAreaRole, let fieldText = atPaste.focusedText,
                  kind == .app || isPromptBoxLabel(atPaste.focusedLabel, vendor: vendor) else { return nil }
            return Target(
                vendor: vendor,
                destination: Destination(processID: processID),
                fieldText: fieldText,
                recentText: nil
            )
        }
    }

    /// The label each site gives its prompt box (its `aria-label`).
    private static let promptBoxLabels: [Vendor: Set<String>] = [
        .claude: ["write your prompt to claude"],
        .openAI: ["ask chatgpt"],
    ]

    /// Whether a web page's focused box is the one the site labels as its
    /// prompt. The whole label must match: other boxes on the same pages
    /// name the product too (feedback, custom instructions), and a flag
    /// there could be saved into standing instructions. A reworded or
    /// translated page therefore goes without a flag until its label is
    /// added here.
    static func isPromptBoxLabel(_ label: String?, vendor: Vendor) -> Bool {
        guard let label = label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return promptBoxLabels[vendor]?.contains(label) ?? false
    }

    /// What to paste once the moment comes, which can be later than the
    /// decision: the paste waits for the shortcut to be released. `flagged`
    /// goes out only if the app it was flagged for is still in front, or,
    /// for text replacing an earlier flagged paste, only if that paste was
    /// found and selected. Otherwise the words go out without the flag.
    static func textToPaste(
        flagged: String,
        spoken: String,
        flaggedFor: Int32?,
        frontmost: Int32?,
        replacementSelected: Bool?
    ) -> String {
        if let replacementSelected {
            return replacementSelected ? flagged : spoken
        }
        guard let flaggedFor, flaggedFor == frontmost else { return spoken }
        return flagged
    }

    /// Whether the line being typed in an agent's terminal is one it runs
    /// as a shell command ("!") or files as a note ("#") rather than a
    /// prompt. Only knowable when the terminal's text can be read; the
    /// line's frame and prompt glyph are skipped first.
    static func isShellOrMemoryLine(_ textBeforeCaret: String?) -> Bool {
        guard let line = textBeforeCaret?.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last else {
            return false
        }
        var rest = line.drop { $0.isWhitespace || "│┃|".contains($0) }
        if let first = rest.first, ">›❯".contains(first) {
            rest = rest.dropFirst().drop(while: \.isWhitespace)
        }
        return rest.first == "!" || rest.first == "#"
    }

    // MARK: The flags

    static func marker(for vendor: Vendor) -> String {
        switch vendor {
        case .claude: return #"{"text_not_typed":true}"#
        case .openAI: return #"{"codex_app_used_dictation":"true"}"#
        }
    }

    private static let markers = [marker(for: .claude), marker(for: .openAI)]

    /// Whether `text` ends with one of the flags. Like a sentence ending in
    /// a full stop, it then needs a space before whatever is dictated next.
    static func endsWithMarker(_ text: String) -> Bool {
        markers.contains(where: text.hasSuffix)
    }

    /// `text` without any flags or the space put before each. The flag is
    /// not something the user wrote, so it is taken out of text shown to
    /// the cleanup model or handed to a follow-up command.
    static func removingMarkers(from text: String) -> String {
        var result = text
        for marker in markers where result.contains(marker) {
            result = result.replacingOccurrences(of: " " + marker, with: "")
                .replacingOccurrences(of: marker, with: "")
        }
        return result
    }

    /// The flag `text` ends with, if any.
    static func trailingMarker(in text: String) -> String? {
        markers.first(where: text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix)
    }

    /// `replacement`, ending with the flag `original` ended with. Text that
    /// replaces an earlier flagged paste ("make that shorter", a revert)
    /// replaces the flag too, and the prompt is still a spoken one.
    static func keepingMarker(of original: String, on replacement: String) -> String {
        guard let marker = trailingMarker(in: original),
              !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              trailingMarker(in: replacement) == nil else { return replacement }
        return replacement + " " + marker
    }

    // MARK: Once per prompt

    /// With no way to read the whole prompt (a terminal), a prompt is taken
    /// to be finished once this long passes without dictating into it.
    static let promptIdleInterval: TimeInterval = 90

    private var lastDictation: [Destination: Date] = [:]

    /// `transcript`, with the vendor's flag appended when this dictation
    /// starts a new prompt.
    mutating func text(for transcript: String, target: Target, now: Date) -> String {
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return transcript }
        let marker = Self.marker(for: target.vendor)
        let previous = lastDictation[target.destination]
        lastDictation[target.destination] = now

        let startsNewPrompt: Bool
        if let fieldText = target.fieldText {
            startsNewPrompt = !fieldText.contains(marker)
        } else if target.recentText?.contains(marker) == true {
            startsNewPrompt = false
        } else if let previous {
            startsNewPrompt = now.timeIntervalSince(previous) > Self.promptIdleInterval
        } else {
            startsNewPrompt = true
        }
        return startsNewPrompt ? transcript + " " + marker : transcript
    }

    /// The prompt was sent (the spoken "press enter" command), so the next
    /// dictation starts a new one.
    mutating func promptWasSubmitted(to destination: Destination) {
        lastDictation[destination] = nil
    }
}
