import AppKit
import ApplicationServices

/// Reads what is in front of the user and turns it into a
/// `WindowContextSnapshot`; dictation's context capture goes through it.
/// (ScreenTextService's tree walk and the meetings roster still make their
/// own reads, with their own budgets.)
///
/// - All Accessibility messages go out on one serial queue, never the main
///   thread. Callers that must decide synchronously (the dictation hotkey)
///   wait a bounded time and get a partial snapshot if the queue is slow.
/// - The process-wide messaging timeout is lowered once from the system's
///   ~6 s to 0.25 s, and each read gets a tighter budget clipped to the
///   capture's deadline (~150 ms). A hung app costs one short timeout, after
///   which the capture stops talking to it and returns what it has.
/// - The application element is cached per pid and warmed when an app is
///   activated, so the first message to an app (11–28 ms, sometimes more)
///   is paid before the hotkey, not during it.
///
/// Re-implements the bounded-snapshot approach of Hyprnote's
/// meeting-capture `AXSnapshotReader` (MIT); see THIRD_PARTY_NOTICES.md.
final class WindowContextProvider: @unchecked Sendable {
    static let shared = WindowContextProvider()

    struct Fields: OptionSet, Sendable {
        let rawValue: Int
        /// The focused element's selected text.
        static let selection = Fields(rawValue: 1 << 0)
        /// Text before the caret in the focused editable element.
        static let caretText = Fields(rawValue: 1 << 1)
        /// A browser's page URL via `AXDocument`.
        static let document = Fields(rawValue: 1 << 2)
        /// For browsers without `AXDocument`: a shallow, node-capped search
        /// for the address-bar field.
        static let addressBar = Fields(rawValue: 1 << 3)
        /// Foreground jobs when the frontmost app is a terminal (sysctl,
        /// no Accessibility).
        static let terminal = Fields(rawValue: 1 << 4)

        /// App identity, focused window title and a browser's page URL.
        static let window: Fields = [.document]
        /// What the hotkey needs right away: cheap reads only.
        static let hotkey: Fields = [.selection, .document]
        static let full: Fields = [.selection, .caretText, .document, .addressBar, .terminal]
    }

    /// Process-wide ceiling on any one Accessibility message.
    static let globalMessagingTimeout: Float = 0.25
    /// Budget for single-attribute reads (title, role, selection, URL).
    static let cheapReadBudget: TimeInterval = 0.05
    /// Budget for reads that can carry a whole document (`AXValue`).
    static let valueReadBudget: TimeInterval = 0.1
    /// Hard cap for one capture; warm captures take a few milliseconds.
    static let captureDeadline: TimeInterval = 0.15
    /// How long a synchronous caller waits for the queue before taking a
    /// partial snapshot.
    static let synchronousWait: TimeInterval = captureDeadline + 0.03
    /// The selection mutation gets this much longer than a capture.
    static let selectionExtraTime: TimeInterval = 0.1
    /// A timed-out synchronous caller borrows title and URL from a capture
    /// of the same app at most this old.
    static let partialSnapshotBorrowAge: TimeInterval = 2
    /// Address-bar search limits.
    static let addressBarNodeCap = 80
    static let addressBarDepthCap = 7
    /// Bound on cached application elements; the cache is cleared past it.
    static let applicationElementCacheLimit = 64

    private let queue = DispatchQueue(label: "com.kuberwastaken.megaphone.window-context", qos: .userInitiated)
    private let lock = NSLock()
    private var latest: WindowContextSnapshot?
    private var started = false
    /// Queue-confined.
    private var applicationElements: [pid_t: AXUIElement] = [:]

    private init() {}

    // MARK: Lifecycle

    /// Lowers the messaging timeout and starts warming apps as they are
    /// activated. Idempotent; call once at launch.
    func start() {
        lock.lock()
        let alreadyStarted = started
        started = true
        lock.unlock()
        guard !alreadyStarted else { return }

        queue.async {
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.globalMessagingTimeout)
        }
        // The singleton lives for the whole process, so the observers are
        // never removed.
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.warm(pid: app.processIdentifier)
        }
        center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self?.queue.async { self?.applicationElements[pid] = nil }
        }
        if let frontmost = NSWorkspace.shared.frontmostApplication {
            warm(pid: frontmost.processIdentifier)
        }
    }

    // MARK: Snapshots

    /// The most recent completed capture, if younger than `maxAge`. Never
    /// blocks.
    func latestSnapshot(maxAge: TimeInterval) -> WindowContextSnapshot? {
        lock.lock()
        let snapshot = latest
        lock.unlock()
        guard let snapshot, Date().timeIntervalSince(snapshot.capturedAt) <= maxAge else { return nil }
        return snapshot
    }

    /// The same, only if it is for `pid`.
    func latestSnapshot(forProcess pid: pid_t?, maxAge: TimeInterval) -> WindowContextSnapshot? {
        guard let pid, let snapshot = latestSnapshot(maxAge: maxAge), snapshot.processIdentifier == pid else { return nil }
        return snapshot
    }

    /// A snapshot of the frontmost app, read on the provider's queue.
    func capture(_ fields: Fields) async -> WindowContextSnapshot {
        let target = Target.frontmost()
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.read(target, fields: fields, onQueue: true))
            }
        }
    }

    /// A snapshot for callers that must decide now. The reads still run on
    /// the provider's queue; the caller waits at most `synchronousWait` and
    /// otherwise gets the app's identity, plus the title and URL of a capture
    /// of the same app from the last two seconds, with `complete == false`.
    func captureWaiting(_ fields: Fields) -> WindowContextSnapshot {
        let target = Target.frontmost()
        if target?.pid == getpid() {
            // Our own windows answer on our own main thread, so waiting for
            // the queue from the main thread would only run into the
            // timeout. In-process reads cannot hang on another app.
            return read(target, fields: fields, onQueue: false)
        }
        let pending = enqueue { self.read(target, fields: fields, onQueue: true) }
        if let snapshot = pending.wait(timeout: Self.synchronousWait) {
            return snapshot
        }
        var partial = Self.identitySnapshot(for: target)
        partial.complete = false
        if let recent = latestSnapshot(forProcess: target?.pid, maxAge: Self.partialSnapshotBorrowAge) {
            partial.windowTitle = recent.windowTitle
            partial.documentURL = recent.documentURL
            partial.pageTitle = recent.pageTitle
        }
        return partial
    }

    /// Selects `text` only when it is still immediately before the caret in
    /// the focused editable element, so a follow-up edit never touches text
    /// the user has since changed. Runs on the provider's queue with short
    /// timeouts; if the queue does not answer in time nothing is selected.
    func selectTextImmediatelyBeforeCaret(matching text: String) -> Bool {
        guard let target = Target.frontmost() else { return false }
        let gate = CommitGate()
        if target.pid == getpid() {
            return performSelection(matching: text, in: target, gate: gate, onQueue: false)
        }
        let pending = enqueue { self.performSelection(matching: text, in: target, gate: gate, onQueue: true) }
        if let selected = pending.wait(timeout: Self.synchronousWait + Self.selectionExtraTime) {
            return selected
        }
        if gate.cancel() {
            return false
        }
        // The selection is already being applied; its own timeout bounds this.
        return pending.wait(timeout: Double(Self.globalMessagingTimeout)) ?? false
    }

    /// Runs `work` on the provider's queue; the caller decides how long to
    /// wait for it.
    private func enqueue<Value>(_ work: @escaping @Sendable () -> Value) -> Pending<Value> {
        let pending = Pending<Value>()
        queue.async { pending.finish(work()) }
        return pending
    }

    // MARK: Queue work

    private func warm(pid: pid_t) {
        queue.async {
            guard AXIsProcessTrusted() else { return }
            var reader = Reader(deadline: Self.now() + Self.valueReadBudget)
            let app = self.applicationElement(for: pid)
            _ = reader.element(app, kAXFocusedWindowAttribute, budget: Self.valueReadBudget)
        }
    }

    /// The cache is confined to the queue; off it (our own app) a fresh
    /// element is created.
    private func applicationElement(for pid: pid_t, onQueue: Bool = true) -> AXUIElement {
        guard onQueue else { return AXUIElementCreateApplication(pid) }
        if let cached = applicationElements[pid] { return cached }
        if applicationElements.count >= Self.applicationElementCacheLimit { applicationElements.removeAll() }
        let element = AXUIElementCreateApplication(pid)
        applicationElements[pid] = element
        return element
    }

    private func read(_ target: Target?, fields: Fields, onQueue: Bool) -> WindowContextSnapshot {
        var snapshot = Self.identitySnapshot(for: target)
        guard let target else { return snapshot }
        let isBrowser = KnownApps.isBrowser(target.bundleIdentifier)
        let isTerminal = KnownApps.isTerminal(target.bundleIdentifier)

        if AXIsProcessTrusted() {
            var reader = Reader(deadline: Self.now() + Self.captureDeadline)
            let app = applicationElement(for: target.pid, onQueue: onQueue)

            // AXWindows can be empty for an app on another Space while the
            // focused and main window still answer, so ask for those first.
            // With no usable window (seen while the screen is locked) some
            // apps answer with the application element itself.
            func usable(_ element: AXUIElement?) -> AXUIElement? {
                element.flatMap { CFEqual($0, app) ? nil : $0 }
            }
            let focusedWindow = usable(reader.element(app, kAXFocusedWindowAttribute))
            let mainWindow = focusedWindow == nil ? usable(reader.element(app, kAXMainWindowAttribute)) : nil
            let window = focusedWindow ?? mainWindow ?? reader.elements(app, kAXWindowsAttribute)?.first
            snapshot.windowTitle = CaretText.flattened(window.flatMap { reader.rawString($0, kAXTitleAttribute) })

            var focusedElement: AXUIElement?
            if !fields.isDisjoint(with: [.selection, .caretText]) {
                focusedElement = reader.element(app, kAXFocusedUIElementAttribute)
            }
            if fields.contains(.selection) {
                snapshot.selectedText = focusedElement.flatMap { reader.rawString($0, kAXSelectedTextAttribute) }
                    ?? reader.rawString(app, kAXSelectedTextAttribute)
            }
            if fields.contains(.document), isBrowser {
                snapshot.documentURL = documentURL(focusedWindow: focusedWindow, app: app, fallback: window, reader: &reader)
                if snapshot.documentURL == nil, fields.contains(.addressBar), let window {
                    snapshot.documentURL = addressBarURL(in: window, reader: &reader)
                }
            }
            if fields.contains(.caretText), let focusedElement {
                snapshot.textBeforeCaret = textBeforeCaret(in: focusedElement, reader: &reader)
            }
            snapshot.complete = reader.complete
        } else {
            snapshot.complete = false
        }

        if isBrowser, let title = snapshot.windowTitle {
            let page = BrowserTitle.clean(title)
            snapshot.pageTitle = page.isEmpty ? nil : page
        }
        if fields.contains(.terminal), isTerminal {
            snapshot.terminal = TerminalProcessReader.hint(forTerminalPID: target.pid, windowTitle: snapshot.windowTitle)
        }

        lock.lock()
        latest = snapshot
        lock.unlock()
        return snapshot
    }

    /// `AXDocument` of the focused window, then of the main window.
    private func documentURL(
        focusedWindow: AXUIElement?,
        app: AXUIElement,
        fallback: AXUIElement?,
        reader: inout Reader
    ) -> String? {
        guard let focusedWindow else {
            return fallback.flatMap { reader.url($0, kAXDocumentAttribute) }
        }
        if let url = reader.url(focusedWindow, kAXDocumentAttribute) {
            return url
        }
        guard let mainWindow = reader.element(app, kAXMainWindowAttribute),
              !CFEqual(mainWindow, app), !CFEqual(mainWindow, focusedWindow) else { return nil }
        return reader.url(mainWindow, kAXDocumentAttribute)
    }

    /// Breadth-first through the window's chrome, never into page content,
    /// looking for a text field whose value is URL-shaped. Capped in nodes
    /// and depth as well as by the capture deadline.
    private func addressBarURL(in window: AXUIElement, reader: inout Reader) -> String? {
        let skippedRoles: Set<String> = ["AXWebArea", "AXScrollArea", "AXTable", "AXOutline", "AXList", "AXMenuBar"]
        var frontier: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        while visited < frontier.count, visited < Self.addressBarNodeCap, !reader.aborted {
            let (element, depth) = frontier[visited]
            visited += 1
            let role = reader.rawString(element, kAXRoleAttribute) ?? ""
            if role == "AXTextField" || role == "AXComboBox" {
                if let value = reader.rawString(element, kAXValueAttribute),
                   let url = BrowserURL.addressBarURL(fromFieldValue: value) {
                    return url
                }
                continue
            }
            guard depth < Self.addressBarDepthCap, !skippedRoles.contains(role),
                  let children = reader.elements(element, kAXChildrenAttribute) else { continue }
            frontier += children.prefix(max(0, Self.addressBarNodeCap - frontier.count)).map { ($0, depth + 1) }
        }
        if visited >= Self.addressBarNodeCap { reader.complete = false }
        return nil
    }

    private func textBeforeCaret(in element: AXUIElement, reader: inout Reader) -> String? {
        // The range first: elements without one (most non-text focus) cost
        // one message instead of three. The value is read only after the
        // secure-field check.
        guard let range = reader.range(element, kAXSelectedTextRangeAttribute) else { return nil }
        let role = reader.rawString(element, kAXRoleAttribute)
        let subrole = reader.rawString(element, kAXSubroleAttribute)
        guard !CaretText.isSecure(role: role, subrole: subrole),
              let value = reader.rawString(element, kAXValueAttribute, budget: Self.valueReadBudget) else { return nil }
        return CaretText.textBeforeCaret(value: value, selectionLocation: range.location)
    }

    private func performSelection(matching text: String, in target: Target, gate: CommitGate, onQueue: Bool) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        var reader = Reader(deadline: Self.now() + Self.captureDeadline + Self.selectionExtraTime)
        let app = applicationElement(for: target.pid, onQueue: onQueue)
        // The range before the (possibly whole-document) value: a non-empty
        // selection means no match, so skip the expensive read.
        guard let focused = reader.element(app, kAXFocusedUIElementAttribute),
              let selection = reader.range(focused, kAXSelectedTextRangeAttribute),
              selection.length == 0,
              let value = reader.rawString(focused, kAXValueAttribute, budget: Self.valueReadBudget),
              let range = CaretText.rangeSelectingTextBeforeCaret(
                  value: value,
                  selectionLocation: selection.location,
                  selectionLength: selection.length,
                  matching: text
              ) else { return false }
        var newRange = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &newRange),
              gate.commit() else { return false }
        AXUIElementSetMessagingTimeout(focused, Float(Self.valueReadBudget))
        return AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, rangeValue) == .success
    }

    // MARK: Helpers

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func identitySnapshot(for target: Target?) -> WindowContextSnapshot {
        WindowContextSnapshot(
            capturedAt: Date(),
            complete: true,
            appName: target?.name,
            bundleIdentifier: target?.bundleIdentifier,
            processIdentifier: target?.pid
        )
    }

    /// The frontmost app, read on the calling thread: NSWorkspace updates
    /// it through the main run loop, which the provider's queue must not
    /// depend on.
    private struct Target: Sendable {
        let pid: pid_t
        let name: String?
        let bundleIdentifier: String?

        static func frontmost() -> Target? {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return Target(pid: app.processIdentifier, name: app.localizedName, bundleIdentifier: app.bundleIdentifier)
        }
    }

    /// Accessibility reads for one capture, sharing its deadline. After a
    /// read times out the app is treated as unresponsive and every later
    /// read is skipped.
    private struct Reader {
        let deadline: TimeInterval
        var complete = true
        var aborted = false

        mutating func copy(_ element: AXUIElement, _ attribute: String, budget: TimeInterval) -> CFTypeRef? {
            guard !aborted else {
                complete = false
                return nil
            }
            let start = WindowContextProvider.now()
            guard let timeout = CaptureBudget.timeout(remaining: deadline - start, perCall: budget) else {
                complete = false
                aborted = true
                return nil
            }
            AXUIElementSetMessagingTimeout(element, timeout)
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            switch error {
            case .success:
                return value
            case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported:
                return nil
            case .apiDisabled, .notImplemented:
                complete = false
                aborted = true
                return nil
            default:
                // .cannotComplete is both "timed out" and "failed fast";
                // only a read that used up its timeout means the app hangs.
                complete = false
                if CaptureBudget.looksLikeTimeout(elapsed: WindowContextProvider.now() - start, timeout: timeout) {
                    aborted = true
                }
                return nil
            }
        }

        mutating func element(_ element: AXUIElement, _ attribute: String, budget: TimeInterval = WindowContextProvider.cheapReadBudget) -> AXUIElement? {
            guard let value = copy(element, attribute, budget: budget),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return unsafeBitCast(value, to: AXUIElement.self)
        }

        mutating func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
            guard let value = copy(element, attribute, budget: WindowContextProvider.cheapReadBudget),
                  let array = value as? [AnyObject] else { return nil }
            return array.compactMap {
                CFGetTypeID($0) == AXUIElementGetTypeID() ? unsafeBitCast($0, to: AXUIElement.self) : nil
            }
        }

        mutating func rawString(_ element: AXUIElement, _ attribute: String, budget: TimeInterval = WindowContextProvider.cheapReadBudget) -> String? {
            guard let string = copy(element, attribute, budget: budget) as? String, !string.isEmpty else { return nil }
            return string
        }

        mutating func url(_ element: AXUIElement, _ attribute: String) -> String? {
            BrowserURL.string(fromAccessibilityValue: copy(element, attribute, budget: WindowContextProvider.cheapReadBudget))
        }

        mutating func range(_ element: AXUIElement, _ attribute: String) -> CFRange? {
            guard let value = copy(element, attribute, budget: WindowContextProvider.cheapReadBudget),
                  CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            return AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cfRange, &range) ? range : nil
        }
    }
}

/// A value the provider's queue hands to a caller waiting a bounded time.
private final class Pending<Value>: @unchecked Sendable {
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

/// Lets a caller that stopped waiting stop a mutation that has not started
/// yet, without racing one that already has.
private final class CommitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var committed = false

    /// True when the mutation may proceed.
    func commit() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return false }
        committed = true
        return true
    }

    /// True when the mutation was stopped before it started.
    func cancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !committed else { return false }
        cancelled = true
        return true
    }
}
