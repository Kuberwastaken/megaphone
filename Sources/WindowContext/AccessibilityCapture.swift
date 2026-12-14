import Foundation

/// The capture logic behind `WindowContextProvider`, written against a
/// small Accessibility interface so it can be driven by a fake in tests:
/// read order, per-read budgets, the capture deadline, giving up on an app
/// that stops answering, and the guarded selection change. The live
/// interface over `AXUIElement` is in WindowContextProvider.swift.

/// Which parts of a snapshot to read.
struct WindowContextFields: OptionSet, Sendable {
    let rawValue: Int
    /// The focused element's selected text.
    static let selection = WindowContextFields(rawValue: 1 << 0)
    /// Text before the caret in the focused editable element.
    static let caretText = WindowContextFields(rawValue: 1 << 1)
    /// A browser's page URL via `AXDocument`.
    static let document = WindowContextFields(rawValue: 1 << 2)
    /// Foreground jobs when the frontmost app is a terminal (sysctl, no
    /// Accessibility).
    static let terminal = WindowContextFields(rawValue: 1 << 4)
    /// What kind of element has focus and, for a text box, all of its text.
    static let focusedField = WindowContextFields(rawValue: 1 << 5)

    /// App identity, focused window title and a browser's page URL.
    static let window: WindowContextFields = [.document]
    /// What the hotkey needs right away: cheap reads only.
    static let hotkey: WindowContextFields = [.selection, .document]
    static let full: WindowContextFields = [.selection, .caretText, .document, .terminal]
    /// What is about to receive a paste: where it is going and what is
    /// already there.
    static let pasteCheck: WindowContextFields = [.document, .terminal, .caretText, .focusedField]
}

/// A value read from an Accessibility attribute.
enum AXAttributeValue<Element> {
    case element(Element)
    case elements([Element])
    case string(String)
    case url(String)
    case range(location: Int, length: Int)
    case other
}

enum AXReadOutcome<Element> {
    case value(AXAttributeValue<Element>)
    /// No value, or the attribute isn't supported: an answer, not a failure.
    case absent
    /// The app did not answer (timed out) or failed; whether it hangs is
    /// judged from how long the read took.
    case failed
    /// Accessibility is off for us or not implemented by the app.
    case disabled
}

enum AXWriteOutcome {
    case success
    case failed
    case disabled
}

/// The Accessibility operations the capture needs.
protocol AccessibilityBackend {
    associatedtype Element
    /// Monotonic seconds.
    func now() -> TimeInterval
    func read(_ attribute: String, of element: Element, timeout: Float) -> AXReadOutcome<Element>
    func setSelectedRange(location: Int, length: Int, of element: Element, timeout: Float) -> AXWriteOutcome
    func isSame(_ lhs: Element, _ rhs: Element) -> Bool
}

/// Time limits for one capture.
struct CapturePolicy: Sendable, Equatable {
    /// Hard cap on the whole capture.
    var deadline: TimeInterval
    /// Single-attribute reads (title, role, selection, URL).
    var readBudget: TimeInterval
    /// Reads that can carry a whole document (`AXValue`).
    var valueReadBudget: TimeInterval

    /// The hotkey: warm captures take a few milliseconds.
    static let synchronous = CapturePolicy(deadline: 0.15, readBudget: 0.05, valueReadBudget: 0.1)
    /// A second try at the hotkey's selection, still waited for.
    static let synchronousRetry = CapturePolicy(deadline: 0.5, readBudget: 0.25, valueReadBudget: 0.25)
    /// The session context, read off the hotkey path: nobody waits on it
    /// right away, so slow apps get time to answer.
    static let background = CapturePolicy(deadline: 1.5, readBudget: 0.25, valueReadBudget: 0.5)
}

/// Time limits for selecting the previous dictation before replacing it.
/// The user is already waiting on the edit, and a selection that fails or
/// lands late turns a replacement into an append, so these are generous.
struct SelectionChangePolicy: Sendable, Equatable {
    var reads: CapturePolicy
    var setTimeout: TimeInterval
    /// Reading the range back after a set that timed out.
    var confirmTimeout: TimeInterval

    static let standard = SelectionChangePolicy(
        reads: CapturePolicy(deadline: 1.0, readBudget: 1.0, valueReadBudget: 1.0),
        setTimeout: 1.0,
        confirmTimeout: 0.5
    )

    /// The longest the whole change can take.
    var worstCase: TimeInterval { reads.deadline + setTimeout + confirmTimeout }
}

/// What one capture read.
struct CaptureResult: Equatable {
    var windowTitle: String?
    var documentURL: String?
    var selectedText: String?
    var textBeforeCaret: String?
    var focusedRole: String?
    var focusedLabel: String?
    var focusedText: String?
    /// False only when the selection reads ran out of time; a fast failure
    /// counts as known (no selection available).
    var selectionKnown = false
    /// False when any read failed or timed out, or the deadline passed.
    var complete = true
}

/// Accessibility reads sharing one deadline. After a read times out the app
/// is treated as unresponsive and every later read is skipped.
struct AccessibilityReader<Backend: AccessibilityBackend> {
    let backend: Backend
    let deadline: TimeInterval
    var complete = true
    var aborted = false
    /// A read timed out or the deadline passed: some answer is missing for
    /// lack of time, as opposed to the app saying no.
    var timedOut = false

    init(backend: Backend, deadline: TimeInterval) {
        self.backend = backend
        self.deadline = deadline
    }

    mutating func copy(_ element: Backend.Element, _ attribute: String, budget: TimeInterval) -> AXAttributeValue<Backend.Element>? {
        guard !aborted else {
            complete = false
            return nil
        }
        let start = backend.now()
        guard let timeout = CaptureBudget.timeout(remaining: deadline - start, perCall: budget) else {
            complete = false
            aborted = true
            timedOut = true
            return nil
        }
        switch backend.read(attribute, of: element, timeout: timeout) {
        case .value(let value):
            return value
        case .absent:
            return nil
        case .disabled:
            complete = false
            aborted = true
            return nil
        case .failed:
            // "Cannot complete" is both "timed out" and "failed fast"; only
            // a read that used up its timeout means the app hangs.
            complete = false
            if CaptureBudget.looksLikeTimeout(elapsed: backend.now() - start, timeout: timeout) {
                aborted = true
                timedOut = true
            }
            return nil
        }
    }

    mutating func element(_ element: Backend.Element, _ attribute: String, budget: TimeInterval) -> Backend.Element? {
        if case .element(let value)? = copy(element, attribute, budget: budget) { return value }
        return nil
    }

    mutating func elements(_ element: Backend.Element, _ attribute: String, budget: TimeInterval) -> [Backend.Element]? {
        if case .elements(let value)? = copy(element, attribute, budget: budget) { return value }
        return nil
    }

    mutating func string(_ element: Backend.Element, _ attribute: String, budget: TimeInterval) -> String? {
        if case .string(let value)? = copy(element, attribute, budget: budget), !value.isEmpty { return value }
        return nil
    }

    /// Like `string`, but an empty answer stays an empty string: "the box
    /// is empty" is an answer, where nil means there was none.
    mutating func text(_ element: Backend.Element, _ attribute: String, budget: TimeInterval) -> String? {
        if case .string(let value)? = copy(element, attribute, budget: budget) { return value }
        return nil
    }

    mutating func url(_ element: Backend.Element, _ attribute: String, budget: TimeInterval) -> String? {
        switch copy(element, attribute, budget: budget) {
        case .url(let value)?, .string(let value)?:
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        default:
            return nil
        }
    }

    mutating func range(_ element: Backend.Element, _ attribute: String, budget: TimeInterval) -> (location: Int, length: Int)? {
        if case .range(let location, let length)? = copy(element, attribute, budget: budget) { return (location, length) }
        return nil
    }
}

struct AccessibilityCapture<Backend: AccessibilityBackend> {
    let backend: Backend

    static var focusedWindow: String { "AXFocusedWindow" }
    static var mainWindow: String { "AXMainWindow" }
    static var windows: String { "AXWindows" }
    static var title: String { "AXTitle" }
    static var focusedElement: String { "AXFocusedUIElement" }
    static var selectedText: String { "AXSelectedText" }
    static var selectedTextRange: String { "AXSelectedTextRange" }
    static var value: String { "AXValue" }
    static var role: String { "AXRole" }
    static var subrole: String { "AXSubrole" }
    static var elementDescription: String { "AXDescription" }
    static var document: String { "AXDocument" }

    func capture(
        app: Backend.Element,
        fields: WindowContextFields,
        isBrowser: Bool,
        policy: CapturePolicy
    ) -> CaptureResult {
        var reader = AccessibilityReader(backend: backend, deadline: backend.now() + policy.deadline)
        var result = CaptureResult()
        let budget = policy.readBudget

        // The focused element and its selection first, with the whole
        // capture budget open to them: Edit mode decides on the selection,
        // and a first message to an app can take tens of milliseconds.
        var focusedElement: Backend.Element?
        if !fields.isDisjoint(with: [.selection, .caretText, .focusedField]) {
            focusedElement = reader.element(app, Self.focusedElement, budget: policy.deadline)
        }
        if fields.contains(.selection) {
            result.selectedText = focusedElement.flatMap { reader.string($0, Self.selectedText, budget: policy.deadline) }
                ?? reader.string(app, Self.selectedText, budget: policy.deadline)
            // Unknown only when time ran out. An app that fails at once or
            // has no Accessibility cannot report a selection, so it has none
            // to edit, which is how the hotkey always treated it.
            result.selectionKnown = !reader.timedOut
        }

        // AXWindows can be empty for an app on another Space while the
        // focused and main window still answer, so ask for those first.
        // With no usable window (seen while the screen is locked) some apps
        // answer with the application element itself.
        func usable(_ element: Backend.Element?) -> Backend.Element? {
            element.flatMap { backend.isSame($0, app) ? nil : $0 }
        }
        let focusedWindow = usable(reader.element(app, Self.focusedWindow, budget: budget))
        let mainWindow = focusedWindow == nil ? usable(reader.element(app, Self.mainWindow, budget: budget)) : nil
        let window = focusedWindow ?? mainWindow ?? reader.elements(app, Self.windows, budget: budget)?.first
        result.windowTitle = CaretText.flattened(window.flatMap { reader.string($0, Self.title, budget: budget) })

        if fields.contains(.document), isBrowser {
            result.documentURL = documentURL(focusedWindow: focusedWindow, app: app, fallback: window, budget: budget, reader: &reader)
        }
        if fields.contains(.focusedField), let focusedElement {
            readFocusedField(focusedElement, caretText: fields.contains(.caretText), policy: policy, reader: &reader, into: &result)
        } else if fields.contains(.caretText), let focusedElement {
            result.textBeforeCaret = textBeforeCaret(in: focusedElement, policy: policy, reader: &reader)
        }
        result.complete = reader.complete
        return result
    }

    /// `AXDocument` of the focused window, then of the main window.
    private func documentURL(
        focusedWindow: Backend.Element?,
        app: Backend.Element,
        fallback: Backend.Element?,
        budget: TimeInterval,
        reader: inout AccessibilityReader<Backend>
    ) -> String? {
        guard let focusedWindow else {
            return fallback.flatMap { reader.url($0, Self.document, budget: budget) }
        }
        if let url = reader.url(focusedWindow, Self.document, budget: budget) {
            return url
        }
        guard let mainWindow = reader.element(app, Self.mainWindow, budget: budget),
              !backend.isSame(mainWindow, app), !backend.isSame(mainWindow, focusedWindow) else { return nil }
        return reader.url(mainWindow, Self.document, budget: budget)
    }

    /// The focused element's role and label and, for a text box, all of its
    /// text, plus the text before the caret when asked. The value is read
    /// once for both: in a terminal it is the whole scrollback. Only text
    /// is read, and never from a password field.
    private func readFocusedField(
        _ element: Backend.Element,
        caretText: Bool,
        policy: CapturePolicy,
        reader: inout AccessibilityReader<Backend>,
        into result: inout CaptureResult
    ) {
        let role = reader.string(element, Self.role, budget: policy.readBudget)
        result.focusedRole = role
        result.focusedLabel = reader.string(element, Self.elementDescription, budget: policy.readBudget)
            ?? reader.string(element, Self.title, budget: policy.readBudget)
        let range = caretText ? reader.range(element, Self.selectedTextRange, budget: policy.readBudget) : nil
        let isTextBox = CaretText.isTextBox(role: role)
        guard isTextBox || range != nil,
              !CaretText.isSecure(role: role, subrole: reader.string(element, Self.subrole, budget: policy.readBudget)),
              let value = reader.text(element, Self.value, budget: policy.valueReadBudget) else { return }
        if isTextBox {
            result.focusedText = CaretText.fieldText(value)
        }
        if let range {
            result.textBeforeCaret = CaretText.textBeforeCaret(value: value, selectionLocation: range.location)
        }
    }

    private func textBeforeCaret(
        in element: Backend.Element,
        policy: CapturePolicy,
        reader: inout AccessibilityReader<Backend>
    ) -> String? {
        // The range first: elements without one (most non-text focus) cost
        // one message instead of three. The value is read only after the
        // secure-field check.
        guard let range = reader.range(element, Self.selectedTextRange, budget: policy.readBudget) else { return nil }
        let role = reader.string(element, Self.role, budget: policy.readBudget)
        let subrole = reader.string(element, Self.subrole, budget: policy.readBudget)
        guard !CaretText.isSecure(role: role, subrole: subrole),
              let value = reader.string(element, Self.value, budget: policy.valueReadBudget) else { return nil }
        return CaretText.textBeforeCaret(value: value, selectionLocation: range.location)
    }

    /// Selects `text` only when it is still immediately before an empty
    /// selection in the focused element. `gate` lets a caller that stopped
    /// waiting prevent the change if it has not been sent yet. A set that
    /// times out may still be applied when the app unblocks, so the range
    /// is read back before reporting failure.
    func selectTextBeforeCaret(
        app: Backend.Element,
        matching text: String,
        gate: CommitGate,
        policy changePolicy: SelectionChangePolicy
    ) -> Bool {
        let policy = changePolicy.reads
        var reader = AccessibilityReader(backend: backend, deadline: backend.now() + policy.deadline)
        // The range before the (possibly whole-document) value: a non-empty
        // selection means no match, so skip the expensive read.
        guard let focused = reader.element(app, Self.focusedElement, budget: policy.readBudget),
              let selection = reader.range(focused, Self.selectedTextRange, budget: policy.readBudget),
              selection.length == 0,
              let value = reader.string(focused, Self.value, budget: policy.valueReadBudget),
              let range = CaretText.rangeSelectingTextBeforeCaret(
                  value: value,
                  selectionLocation: selection.location,
                  selectionLength: selection.length,
                  matching: text
              ),
              gate.commit() else { return false }
        switch backend.setSelectedRange(
            location: range.location,
            length: range.length,
            of: focused,
            timeout: Float(changePolicy.setTimeout)
        ) {
        case .success:
            return true
        case .disabled:
            return false
        case .failed:
            var confirm = AccessibilityReader(backend: backend, deadline: backend.now() + changePolicy.confirmTimeout)
            guard let now = confirm.range(focused, Self.selectedTextRange, budget: changePolicy.confirmTimeout) else { return false }
            return now.location == range.location && now.length == range.length
        }
    }
}

/// A value handed from a worker queue to a caller waiting a bounded time.
final class Pending<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var stored: Value?

    func finish(_ value: Value) {
        lock.lock()
        stored = value
        lock.unlock()
        done.signal()
    }

    /// The value, or nil if it did not arrive within `timeout`. Can be
    /// called again after a nil to keep waiting.
    func wait(timeout: TimeInterval) -> Value? {
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let value = stored
        done.signal() // let a later wait see it too
        return value
    }
}

/// Lets a caller that stopped waiting stop a change that has not started
/// yet, without racing one that already has.
final class CommitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var committed = false

    /// True when the change may proceed.
    func commit() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return false }
        committed = true
        return true
    }

    /// True when the change was stopped before it started.
    func cancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !committed else { return false }
        cancelled = true
        return true
    }
}
