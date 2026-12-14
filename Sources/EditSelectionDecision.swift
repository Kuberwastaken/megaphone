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

    /// A decision left `.unknown` at the hotkey, made once the user has
    /// finished speaking. Order: an empty transcript is plain dictation
    /// (so the accidental-tap discard still runs, and nothing is read); the
    /// session's own capture if it got the selection; otherwise one bounded
    /// read at stop. If the selection is still unknown, the dictation is
    /// pasted as dictation: an app that cannot report a selection gets
    /// exactly what it got before Edit mode existed, never a dropped
    /// dictation.
    static func resolvePending(
        automatic: Bool,
        transcriptIsEmpty: Bool,
        session: SelectionReading?,
        stopReread: () -> SelectionReading?
    ) -> PendingEditResolution {
        if transcriptIsEmpty { return .dictation }
        let reading: SelectionReading?
        if let session, session.known {
            reading = session
        } else if let stop = stopReread(), stop.known {
            reading = stop
        } else {
            reading = nil
        }
        guard let reading else { return .dictation }
        switch decide(automatic: automatic, manualRequested: true, selectedText: reading.text, selectionKnown: true) {
        case .command(let selectedText): return .command(selectedText: selectedText)
        case .needsSelection: return .needsSelection
        case .dictation, .unknown: return .dictation
        }
    }
}

/// A selection as one capture saw it.
struct SelectionReading: Equatable {
    var text: String?
    /// False when the read ran out of time.
    var known: Bool
}

/// What a session that started as "selection pending" turns out to be.
enum PendingEditResolution: Equatable {
    case dictation
    case command(selectedText: String)
    /// Manual style with the modifier held and nothing selected: the same
    /// refusal main gives at the hotkey, with the words kept in history.
    case needsSelection

    /// The session was prepared for Edit mode at the hotkey; as dictation it
    /// must use a dictation cleanup session instead.
    var discardsPreparedEditSession: Bool { self == .dictation }
}

/// Why an Edit-mode dictation was not applied.
struct EditSelectionError: LocalizedError, Equatable {
    let rawTranscript: String

    static func noSelection(rawTranscript: String) -> EditSelectionError {
        EditSelectionError(rawTranscript: rawTranscript)
    }

    var errorDescription: String? { "Select text to transform first." }
}
