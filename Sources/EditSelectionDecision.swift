import Foundation

/// Whether a dictation is an Edit-mode command, decided from the selection
/// at the hotkey. A selection that could not be read is `.unknown`, never
/// "nothing selected": treating it as empty would paste the spoken
/// instruction over the selection (automatic style) or wrongly ask the
/// user to select text (manual style). Pure.
enum EditSelectionDecision: Equatable {
    case dictation
    case command(selectedText: String)
    /// Manual style, modifier held, and nothing is selected.
    case needsSelection
    /// The selection matters here but could not be read.
    case unknown

    /// `automatic` is the Edit mode style; `manualRequested` is whether the
    /// manual-style modifier was held. `selectedText` is the raw selection.
    static func decide(
        automatic: Bool,
        manualRequested: Bool,
        selectedText: String?,
        selectionKnown: Bool
    ) -> EditSelectionDecision {
        if !automatic && !manualRequested { return .dictation }
        guard selectionKnown else { return .unknown }
        let raw = selectedText ?? ""
        if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .command(selectedText: raw)
        }
        return automatic ? .dictation : .needsSelection
    }

    /// A decision left `.unknown` at the hotkey, made again from the
    /// session's own capture (read with more time). The user asked for Edit
    /// mode in manual style, so only the selection is in question.
    static func resolvePending(automatic: Bool, session: WindowContextSnapshot?) -> EditSelectionDecision {
        decide(
            automatic: automatic,
            manualRequested: true,
            selectedText: session?.selectedText,
            selectionKnown: session?.selectionKnown ?? false
        )
    }
}

/// Why an Edit-mode dictation was not applied.
struct EditSelectionError: LocalizedError, Equatable {
    let errorDescription: String?

    static let unreadable = EditSelectionError(
        errorDescription: "Couldn't read the selected text, so nothing was changed. Try again."
    )
    static let noSelection = EditSelectionError(errorDescription: "Select text to transform first.")
}
