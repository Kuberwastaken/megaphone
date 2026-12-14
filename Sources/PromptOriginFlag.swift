import Foundation

/// Marks a dictated prompt as spoken, for the AI tool it is going to.
///
/// Claude Code and Codex each record, in their own client protocol, that a
/// prompt was spoken rather than typed (`text_not_typed`; `used_dictation`,
/// carried as `codex_app_used_dictation`). Text arriving through the prompt
/// box cannot set those fields, so the same key is written at the end of the
/// prompt instead, in the vendor's own spelling, where the model can read it.
///
/// It is added once per prompt, not once per dictation: several dictations
/// usually go into one prompt before it is sent.
struct PromptOriginFlag {
    typealias Vendor = PromptSurface.Vendor

    /// The window a dictation is going to. A new title is a new prompt box.
    struct Destination: Hashable {
        let processID: Int32
        let windowTitle: String
    }

    /// With no way to read the prompt box (a terminal), a prompt is taken to
    /// be finished once this long passes without dictating into its window.
    static let promptIdleInterval: TimeInterval = 90

    /// Which vendor's flag a prompt surface gets, or nil when the surface
    /// was not identified with certainty.
    static func vendor(for surface: PromptSurface) -> Vendor? {
        switch surface {
        case .claude: return .claude
        case .openAI: return .openAI
        case .none: return nil
        }
    }

    /// Whether `text` ends with one of the flags. Like a sentence ending in
    /// a full stop, it then needs a space before whatever is dictated next.
    static func endsWithMarker(_ text: String) -> Bool {
        text.hasSuffix(marker(for: .claude)) || text.hasSuffix(marker(for: .openAI))
    }

    static let storageKey = "prompt_origin_flag_enabled"

    /// On unless the user has turned it off.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: storageKey) == nil || defaults.bool(forKey: storageKey)
    }

    static func marker(for vendor: Vendor) -> String {
        switch vendor {
        case .claude: return #"{"text_not_typed":true}"#
        case .openAI: return #"{"codex_app_used_dictation":"true"}"#
        }
    }

    private var lastDictation: [Destination: Date] = [:]

    /// `transcript`, with the vendor's flag appended when this dictation
    /// starts a new prompt. `textBeforeCaret` is the field's text when it
    /// could be read, nil when it could not.
    mutating func text(
        for transcript: String,
        vendor: Vendor,
        destination: Destination,
        textBeforeCaret: String?,
        now: Date
    ) -> String {
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return transcript }
        let marker = Self.marker(for: vendor)
        let previous = lastDictation[destination]
        lastDictation[destination] = now

        let startsNewPrompt: Bool
        if let textBeforeCaret {
            // The field is readable, so it says for itself whether the
            // prompt already carries the flag.
            startsNewPrompt = !textBeforeCaret.contains(marker)
        } else if let previous {
            startsNewPrompt = now.timeIntervalSince(previous) > Self.promptIdleInterval
        } else {
            startsNewPrompt = true
        }
        return startsNewPrompt ? transcript + " " + marker : transcript
    }

    /// The prompt in this window was sent (the spoken "press enter" command),
    /// so the next dictation starts a new one.
    mutating func promptWasSubmitted(to destination: Destination) {
        lastDictation[destination] = nil
    }
}
