import Foundation

/// Pure text logic behind the caret reads, kept apart from the
/// Accessibility calls so it can be tested. Offsets are UTF-16, as
/// `AXSelectedTextRange` reports them.
enum CaretText {
    /// How much text before the caret is captured as continuation context.
    /// Enough to see the current sentence and the previous one; small enough
    /// to stay cheap in the on-device model's prompt.
    static let defaultLimit = 240

    /// Up to `limit` characters immediately before the caret (or before the
    /// selection start: dictation replaces the selection). Nil when the
    /// caret is at the start or only whitespace precedes it. Never splits a
    /// surrogate pair or composed character sequence.
    static func textBeforeCaret(value: String, selectionLocation: Int, limit: Int = defaultLimit) -> String? {
        let valueNSString = value as NSString
        var caret = min(max(selectionLocation, 0), valueNSString.length)
        guard caret > 0 else { return nil }
        if caret < valueNSString.length {
            let composed = valueNSString.rangeOfComposedCharacterSequence(at: caret)
            caret = min(caret, composed.location)
        }
        guard caret > 0 else { return nil }

        let captured = String(valueNSString.substring(to: caret).suffix(limit))
        return captured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : captured
    }

    /// The range to select so that `text` — still sitting immediately before
    /// an empty selection — gets selected, including the one convenience
    /// space dictation appends after it. Nil when the selection is not empty
    /// or the text before the caret no longer matches, so a follow-up edit
    /// never touches text the user has since changed.
    static func rangeSelectingTextBeforeCaret(
        value: String,
        selectionLocation: Int,
        selectionLength: Int,
        matching text: String
    ) -> (location: Int, length: Int)? {
        guard selectionLength == 0 else { return nil }
        let target = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        let valueNSString = value as NSString
        let targetLength = (target as NSString).length
        var caret = selectionLocation
        guard caret >= 0, caret <= valueNSString.length else { return nil }

        if caret > 0,
           let trailingScalar = UnicodeScalar(valueNSString.character(at: caret - 1)),
           CharacterSet.whitespacesAndNewlines.contains(trailingScalar) {
            caret -= 1
        }
        guard caret >= targetLength else { return nil }
        let candidateRange = NSRange(location: caret - targetLength, length: targetLength)
        guard valueNSString.substring(with: candidateRange) == target else { return nil }
        return (candidateRange.location, candidateRange.length + (selectionLocation - caret))
    }

    /// A multi-line text box: a prompt box, a message box, a document.
    static let textAreaRole = "AXTextArea"

    static func isTextBox(role: String?) -> Bool {
        role == textAreaRole || role == "AXTextField"
    }

    /// A one-line field: a find bar, a rename field, a search or settings box.
    static func isSingleLineField(role: String?) -> Bool {
        role == "AXTextField" || role == "AXComboBox" || role == "AXSearchField"
    }

    /// The most text kept from a focused text box. A prompt fits easily; a
    /// whole document does not, and is not kept at all rather than cut,
    /// since a cut text cannot say what the rest contains.
    static let fieldTextLimit = 20_000

    static func fieldText(_ value: String) -> String? {
        (value as NSString).length <= fieldTextLimit ? value : nil
    }

    /// Secure fields report "AXSecureTextField" as the subrole (native
    /// AppKit) or occasionally as the role itself (some web views).
    static func isSecure(role: String?, subrole: String?) -> Bool {
        let marker = "AXSecureTextField"
        return role == marker || subrole == marker
    }

    /// A window title or selection trimmed and flattened to one line.
    static func flattened(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Time limits for one capture. Each Accessibility message gets the smaller
/// of its own budget and what is left of the capture's deadline, so a hung
/// app costs one short timeout instead of the system's ~6 s default.
enum CaptureBudget {
    /// Below this there is no point sending another message.
    static let minimumUsefulTimeout: TimeInterval = 0.003

    static func timeout(remaining: TimeInterval, perCall: TimeInterval) -> Float? {
        guard remaining >= minimumUsefulTimeout else { return nil }
        return Float(min(perCall, remaining))
    }

    /// A failed message that used up (nearly) its whole timeout means the
    /// app is not answering, as opposed to an attribute it doesn't support.
    static func looksLikeTimeout(elapsed: TimeInterval, timeout: Float) -> Bool {
        elapsed >= TimeInterval(timeout) * 0.8
    }
}
